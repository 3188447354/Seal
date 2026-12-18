#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
source Scripts/lib/release-config.sh
source Scripts/lib/xcode-build.sh

# Every distributable package is built from the same optimized Release config.
if [[ -n "${SEAL_IPA_CONFIGURATION:-}" && "$SEAL_IPA_CONFIGURATION" != "Release" ]]; then
  echo "IPA 分发包统一使用 Release 构建；Debug 仅用于 Xcode 本地调试运行。" >&2
  exit 2
fi
if [[ -n "${SEAL_LOOPBACK_TLS_CONFIG:-}" ]]; then
  echo "禁止向分发 IPA 注入本地安装 TLS 私钥。" >&2
  exit 2
fi
configuration="Release"
version="$(seal_release_version "$repo_root")"
build_number="$(seal_build_number "$repo_root")"
if [[ -n "${SEAL_TEST_VERSION:-}" ]]; then
  display_name="${SEAL_TEST_DISPLAY_NAME:-Seal 测试版}"
else
  display_name="${SEAL_DISPLAY_NAME:-Seal}"
fi
derived_data="${SEAL_DERIVED_DATA:-$repo_root/build/DerivedData}"
product="$derived_data/Build/Products/${configuration}-iphoneos/Seal.app"
if [[ -n "${SEAL_TEST_VERSION:-}" ]]; then
  default_output_dir="$repo_root/build/Seal 更新包/测试包"
else
  default_output_dir="$repo_root/build/Seal 更新包"
fi
output_dir="${SEAL_OUTPUT_DIR:-$default_output_dir}"
if [[ -n "${SEAL_TEST_VERSION:-}" ]]; then
  generate_update_manifest="${SEAL_GENERATE_UPDATE_MANIFEST:-0}"
  if [[ "$generate_update_manifest" != "0" ]]; then
    echo "测试包不得生成线上更新清单；请使用 SEAL_GENERATE_UPDATE_MANIFEST=0。" >&2
    exit 2
  fi
else
  generate_update_manifest="${SEAL_GENERATE_UPDATE_MANIFEST:-1}"
fi
if [[ "$generate_update_manifest" != "0" && "$generate_update_manifest" != "1" ]]; then
  echo "SEAL_GENERATE_UPDATE_MANIFEST 只能是 0 或 1。" >&2
  exit 2
fi
final_ipa=""
final_checksum=""
final_manifest="$output_dir/latest.json"
public_base="${SEAL_PUBLIC_BASE_URL:-https://zs.mjorb.eu.cc}"

# The renewal shortcut is a signed binary; on branches where it could not
# be pushed as-is it travels as base64 text and is materialised here,
# before XcodeGen/the build, so the folder resource contains the real
# file. No-op when the binary is already present (normal trees).
shortcut_dir="$repo_root/Seal/Resources/RenewalShortcuts/4c8e5550243f0c39d929d35b5e8496a9818739b9cabbf69cbffd693048e6bb4c"
if [[ ! -s "$shortcut_dir/SealRenewal.shortcut" && -s "$shortcut_dir/SealRenewal.shortcut.b64" ]]; then
  python3 -c 'import base64,pathlib,sys; p=pathlib.Path(sys.argv[1]); p.with_suffix("").write_bytes(base64.b64decode(p.read_text()))' \
    "$shortcut_dir/SealRenewal.shortcut.b64"
fi
rm -f "$shortcut_dir/SealRenewal.shortcut.b64"

# Fail before compiling if local Anisette resources cannot be packaged.
anisette_src="$repo_root/Seal/Resources/Anisette"
for library in libCoreADI.so libstoreservicescore.so; do
  if [[ ! -s "$anisette_src/$library" ]]; then
    echo "::error::Required Anisette library is missing or empty: $library" >&2
    exit 1
  fi
done

mkdir -p "$repo_root/build" "$output_dir"
work_dir="$(mktemp -d "$repo_root/build/.seal-package.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
archive="$work_dir/Seal.ipa"

if [[ "${SEAL_USE_EXISTING_RELEASE_PRODUCT:-0}" != "1" && "${SEAL_SKIP_XCODEGEN:-0}" != "1" ]]; then
  if ! command -v xcodegen >/dev/null 2>&1; then
    echo "error: xcodegen is required to regenerate Seal.xcodeproj from project.yml" >&2
    exit 1
  fi
  xcodegen generate
fi

if [[ "${SEAL_USE_EXISTING_RELEASE_PRODUCT:-0}" != "1" ]]; then
  bash Scripts/ensure-rustbridge.sh
    seal_xcodebuild_release "$repo_root" "$derived_data" "$build_number" "$version" "$display_name"
fi

test -d "$product"
mkdir -p "$work_dir/package/Payload"
# Both paths are under build/ on the same filesystem. APFS clones avoid
# duplicating the uncompressed app while the verified package is staged.
cp -cR "$product" "$work_dir/package/Payload/Seal.app"

# Box guest injection library must ship inside the app. If the embed phase
# did not copy it (plain build, not archive), stage it from build products.
tweak_loader_dst="$work_dir/package/Payload/Seal.app/Frameworks/TweakLoader.dylib"
if [[ ! -f "$tweak_loader_dst" ]]; then
  tweak_loader_src="$derived_data/Build/Products/${configuration}-iphoneos/TweakLoader.dylib"
  if [[ ! -f "$tweak_loader_src" ]]; then
    echo "::error::TweakLoader.dylib not found in app or build products." >&2
    exit 1
  fi
  mkdir -p "$(dirname "$tweak_loader_dst")"
  cp -p "$tweak_loader_src" "$tweak_loader_dst"
fi
# Exactly one copy ships, in Frameworks/. The embed phase can also drop a
# copy at the app root; remove it so verify's one-copy assertion holds.
rm -f "$work_dir/package/Payload/Seal.app/TweakLoader.dylib"

# Keep test bundles and unexpected components out of every distribution package.
# Remove only known test artifacts from this staging copy, never from build products.
python3 - "$work_dir/package/Payload/Seal.app" <<'PYTHON'
import hashlib, pathlib, shutil, sys
app = pathlib.Path(sys.argv[1])
# Unsigned distribution must use canonical IDs; signing tools append their own team ID.
import plistlib
main_info = app / "Info.plist"
with main_info.open("rb") as f:
    main = plistlib.load(f)
old_id = main["CFBundleIdentifier"]
base_id = main.get("SealOriginalBundleIdentifier", "com.mjorb.seal")
if base_id != "com.mjorb.seal" or not (old_id == base_id or old_id.startswith(base_id + ".")):
    raise SystemExit("Unexpected Seal bundle identity")
# The guide is offline-only. Check the signed original before replacing the last good IPA.
key = hashlib.sha256(base_id.lower().encode()).hexdigest()
shortcut = pathlib.Path("RenewalShortcuts") / key / "SealRenewal.shortcut"
source = pathlib.Path("Seal/Resources") / shortcut
if not source.is_file() or not (app / shortcut).is_file():
    raise SystemExit("Missing bundled Seal renewal shortcut")
workflow = source.read_bytes()
if not workflow.startswith(b"AEA1") or (app / shortcut).read_bytes() != workflow:
    raise SystemExit("Invalid or stale bundled Seal renewal shortcut")
main["CFBundleIdentifier"] = base_id
with main_info.open("wb") as f:
    plistlib.dump(main, f, fmt=plistlib.FMT_BINARY, sort_keys=False)
clip_info = app / "PlugIns" / "SealLiveActivity.appex" / "Info.plist"
with clip_info.open("rb") as f:
    extension = plistlib.load(f)
if extension.get("CFBundleIdentifier") != old_id + ".LiveActivity":
    raise SystemExit("Unexpected Live Activity bundle identity")
extension["CFBundleIdentifier"] = base_id + ".LiveActivity"
with clip_info.open("wb") as f:
    plistlib.dump(extension, f, fmt=plistlib.FMT_BINARY, sort_keys=False)
tunnel_info = app / "PlugIns" / "SealTunnel.appex" / "Info.plist"
with tunnel_info.open("rb") as f:
    tunnel = plistlib.load(f)
if tunnel.get("CFBundleIdentifier") != old_id + ".SealTunnel":
    raise SystemExit("Unexpected SealTunnel bundle identity")
tunnel["CFBundleIdentifier"] = base_id + ".SealTunnel"
with tunnel_info.open("wb") as f:
    plistlib.dump(tunnel, f, fmt=plistlib.FMT_BINARY, sort_keys=False)
liveprocess_info = app / "PlugIns" / "BoxLiveProcess.appex" / "Info.plist"
with liveprocess_info.open("rb") as f:
    liveprocess = plistlib.load(f)
if liveprocess.get("CFBundleIdentifier") != old_id + ".BoxLiveProcess":
    raise SystemExit("Unexpected BoxLiveProcess bundle identity")
liveprocess["CFBundleIdentifier"] = base_id + ".BoxLiveProcess"
with liveprocess_info.open("wb") as f:
    plistlib.dump(liveprocess, f, fmt=plistlib.FMT_BINARY, sort_keys=False)
plugins = app / "PlugIns"
if plugins.is_dir():
    for item in plugins.iterdir():
        if item.name.endswith((".xctest", ".xctest.dSYM")):
            if item.is_symlink():
                item.unlink()
            elif item.is_dir():
                shutil.rmtree(item)
            else:
                item.unlink()
    allowed = {"SealLiveActivity.appex", "SealTunnel.appex", "BoxLiveProcess.appex"}
    unexpected = [item.name for item in plugins.iterdir() if item.name not in allowed]
    if unexpected:
        raise SystemExit("Unexpected app components: " + ", ".join(unexpected))
if any(path.name.endswith((".xctest", ".xctest.dSYM")) for path in app.rglob("*")):
    raise SystemExit("Test bundle remains inside packaged app")
PYTHON

# SideStore and other signers read capability requests from the Mach-O. Seed the
# shared group using only a local ad-hoc signature on each executable. The actual
# install still needs signing identities and profiles that authorize the group.
#
# The main app additionally seeds its 128 Box keychain groups. They are derived
# from Seal.entitlements on every package build so the declaration and seed
# cannot drift. `$(AppIdentifierPrefix)` must not be seeded literally: signers
# replace the segment before the first dot with the signing team, so use a
# placeholder team segment. Seal's own group is seeded first; Box groups must
# never become Seal's default credential group on a fresh install.
main_seed_entitlements="$work_dir/SealSeed.entitlements"
python3 - "$repo_root/Seal/Resources/Seal.entitlements" "$main_seed_entitlements" <<'PYTHON'
import plistlib, sys

source_path, output_path = sys.argv[1:]
with open(source_path, "rb") as source:
    entitlements = plistlib.load(source)

placeholder_team = "SEALTEAM00"
prefix = "$(AppIdentifierPrefix)"
declared = entitlements.get("keychain-access-groups")
if not isinstance(declared, list) or len(declared) != 128:
    raise SystemExit("Seal.entitlements must declare exactly 128 Box keychain groups")
if any(not isinstance(group, str) or not group.startswith(prefix) for group in declared):
    raise SystemExit("Box keychain groups must use $(AppIdentifierPrefix)")

seeded = [f"{placeholder_team}.com.mjorb.seal"]
seeded.extend(
    f"{placeholder_team}.{group[len(prefix):]}"
    for group in declared
)
if len(set(seeded)) != 129:
    raise SystemExit("Seeded Seal keychain groups must be unique")
entitlements["keychain-access-groups"] = seeded
# wd 蜂窝安装 DNS：主 App 种子同时带 dns-settings（合并前 wd 单独用
# SealDNS.entitlements 种子；Box 种子不得把它挤掉）。
entitlements["com.apple.developer.networking.networkextension"] = ["dns-settings"]

with open(output_path, "wb") as output:
    plistlib.dump(entitlements, output, fmt=plistlib.FMT_XML, sort_keys=False)
PYTHON
# BoxLiveProcess and SealTunnel need seeds too: without one, signers treat
# the extension as an empty-capability bundle sharing the main profile, and
# increased-memory / App Group / the 128 guest keychain groups are silently
# lost. The appex seed drops the bare box group (never assigned to a guest)
# and puts the extension's own group first so no guest group can become its
# default; Seal's own credential group is never seeded into the extension.
liveprocess_seed_entitlements="$work_dir/BoxLiveProcessSeed.entitlements"
tunnel_seed_entitlements="$work_dir/SealTunnelSeed.entitlements"
python3 - "$repo_root/Seal/Features/Box/LiveProcess/BoxLiveProcess.entitlements" \
  "$liveprocess_seed_entitlements" \
  "$repo_root/SealTunnel/SealTunnel.entitlements" \
  "$tunnel_seed_entitlements" <<'PYTHON'
import plistlib, sys

liveprocess_source, liveprocess_output, tunnel_source, tunnel_output = sys.argv[1:]
placeholder_team = "SEALTEAM00"
prefix = "$(AppIdentifierPrefix)"
bare = "com.mjorb.seal.box.shared"

with open(liveprocess_source, "rb") as source:
    entitlements = plistlib.load(source)
if entitlements.get("com.apple.developer.kernel.increased-memory-limit") is not True:
    raise SystemExit("BoxLiveProcess.entitlements must declare increased-memory-limit")
if "group.com.mjorb.seal.widgets" not in entitlements.get(
        "com.apple.security.application-groups", []):
    raise SystemExit("BoxLiveProcess.entitlements must declare the shared App Group")
declared = entitlements.get("keychain-access-groups")
if not isinstance(declared, list) or len(declared) != 128:
    raise SystemExit("BoxLiveProcess.entitlements must declare exactly 128 Box keychain groups")
if any(not isinstance(group, str) or not group.startswith(prefix) for group in declared):
    raise SystemExit("BoxLiveProcess keychain groups must use $(AppIdentifierPrefix)")
seeded = [f"{placeholder_team}.com.mjorb.seal.BoxLiveProcess"]
seeded.extend(
    f"{placeholder_team}.{group[len(prefix):]}"
    for group in declared
    if group[len(prefix):] != bare
)
if len(seeded) != 128 or len(set(seeded)) != 128:
    raise SystemExit("Seeded BoxLiveProcess keychain groups must be its own group plus 1...127")
entitlements["keychain-access-groups"] = seeded
with open(liveprocess_output, "wb") as output:
    plistlib.dump(entitlements, output, fmt=plistlib.FMT_XML, sort_keys=False)

with open(tunnel_source, "rb") as source:
    tunnel = plistlib.load(source)
if "packet-tunnel-provider" not in tunnel.get(
        "com.apple.developer.networking.networkextension", []):
    raise SystemExit("SealTunnel.entitlements must declare packet-tunnel-provider")
if "keychain-access-groups" in tunnel:
    raise SystemExit("SealTunnel must not seed keychain groups")
with open(tunnel_output, "wb") as output:
    plistlib.dump(tunnel, output, fmt=plistlib.FMT_XML, sort_keys=False)
PYTHON
widget_entitlements="$repo_root/SealLiveActivity/SealWidgets.entitlements"
seed_entitlements() {
  local binary="$1"
  local requested_entitlements="$2"
  local packaged_binary="$work_dir/package/Payload/Seal.app/$binary"
  local entitlement_binary="$work_dir/$(basename "$binary")"
  cp -p "$packaged_binary" "$entitlement_binary"
  /usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der \
    --entitlements "$requested_entitlements" "$entitlement_binary"
  mv "$entitlement_binary" "$packaged_binary"
}
seed_entitlements "Seal" "$main_seed_entitlements"
seed_entitlements "PlugIns/SealLiveActivity.appex/SealLiveActivity" "$widget_entitlements"
seed_entitlements "PlugIns/BoxLiveProcess.appex/BoxLiveProcess" "$liveprocess_seed_entitlements"
seed_entitlements "PlugIns/SealTunnel.appex/SealTunnel" "$tunnel_seed_entitlements"

# Seed assertions: a missing seed must fail packaging, not ship silently.
python3 - "$work_dir/package/Payload/Seal.app" <<'PYTHON'
import pathlib, re, sys

app = pathlib.Path(sys.argv[1])
liveprocess = (app / "PlugIns/BoxLiveProcess.appex/BoxLiveProcess").read_bytes()
for needle in (b"com.apple.developer.kernel.increased-memory-limit",
               b"group.com.mjorb.seal.widgets",
               b"SEALTEAM00.com.mjorb.seal.BoxLiveProcess"):
    if needle not in liveprocess:
        raise SystemExit(f"BoxLiveProcess seed is missing {needle.decode()}")
for suffix in range(1, 128):
    group = f"SEALTEAM00.com.mjorb.seal.box.shared.{suffix}".encode()
    if group not in liveprocess:
        raise SystemExit(f"BoxLiveProcess seed is missing guest group {suffix}")
if re.search(rb"SEALTEAM00\.com\.mjorb\.seal\.box\.shared(?![\d.])", liveprocess):
    raise SystemExit("BoxLiveProcess seed must not contain the bare box group")
if b"SEALTEAM00.com.mjorb.seal" in liveprocess.replace(
        b"SEALTEAM00.com.mjorb.seal.BoxLiveProcess", b"").replace(
        b"SEALTEAM00.com.mjorb.seal.box.shared", b""):
    raise SystemExit("BoxLiveProcess seed must not contain Seal's own credential group")
main_binary = (app / "Seal").read_bytes()
if b"dns-settings" not in main_binary:
    raise SystemExit("Seal seed is missing dns-settings")
tunnel = (app / "PlugIns/SealTunnel.appex/SealTunnel").read_bytes()
for needle in (b"com.apple.developer.networking.networkextension",
               b"packet-tunnel-provider"):
    if needle not in tunnel:
        raise SystemExit(f"SealTunnel seed is missing {needle.decode()}")
PYTHON
# Xcode treats .so as Mach-O binaries and skips them in resources; package the
# local Anisette libraries explicitly so every build uses the same identity source.
anisette_dst="$work_dir/package/Payload/Seal.app/Anisette"
mkdir -p "$anisette_dst"
cp "$anisette_src/libCoreADI.so" "$anisette_dst/"
cp "$anisette_src/libstoreservicescore.so" "$anisette_dst/"

(cd "$work_dir/package" && /usr/bin/zip -qry "$archive" Payload)
staged_sha="$(shasum -a 256 "$archive" | awk '{print $1}')"
staged_name="Seal-${version}-${staged_sha:0:12}.ipa"
archive="$work_dir/$staged_name"
mv "$work_dir/Seal.ipa" "$archive"
final_ipa="$output_dir/$staged_name"
final_checksum="$final_ipa.sha256"
(cd "$work_dir" && shasum -a 256 "$staged_name" > "$staged_name.sha256")
bash Scripts/verify-ipa.sh "$archive"

# Check the actual app and extension metadata before replacing the last good package.
python3 - "$archive" "$version" "$build_number" "$display_name" <<'PYTHON'
import plistlib, sys, zipfile
ipa, expected_version, expected_build, expected_display_name = sys.argv[1:]
with zipfile.ZipFile(ipa) as package:
    app_path = "Payload/Seal.app/Info.plist"
    app_info = plistlib.loads(package.read(app_path))
    if app_info.get("CFBundleDisplayName") != expected_display_name:
        raise SystemExit(
            f"{app_path} display name is {app_info.get('CFBundleDisplayName')!r}; "
            f"expected {expected_display_name!r}"
        )
    for path in (
        app_path,
        "Payload/Seal.app/PlugIns/SealLiveActivity.appex/Info.plist",
        "Payload/Seal.app/PlugIns/SealTunnel.appex/Info.plist",
        "Payload/Seal.app/PlugIns/BoxLiveProcess.appex/Info.plist",
    ):
        info = app_info if path == app_path else plistlib.loads(package.read(path))
        actual = (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion"))
        expected = (expected_version, expected_build)
        if actual != expected:
            raise SystemExit(f"{path} has version/build {actual}; expected {expected}")
PYTHON

if [[ "$generate_update_manifest" == "1" ]]; then
python3 - "$work_dir/latest.json" "$version" "$staged_name" "$staged_sha" "$archive" "$public_base" "$repo_root/RELEASE_NOTES.md" <<'PYTHON'
import datetime, json, pathlib, sys

manifest_path, version, package_name, sha256, ipa_path, public_base, notes_path = sys.argv[1:]
notes = pathlib.Path(notes_path).read_text(encoding="utf-8").splitlines()
if not notes or notes[0].strip() != f"# {version}":
    raise SystemExit("RELEASE_NOTES.md version changed during the build")
message = []
for line in notes[1:]:
    if line.startswith("# "):
        break
    if line.startswith("- "):
        message.append(line[2:].strip())
if not message:
    raise SystemExit("RELEASE_NOTES.md has no update notes for this version")
base = public_base.rstrip("/")
manifest = {
    "schema_version": 1,
    "available": True,
    "version": version,
    "title": f"Seal {version}",
    "message": "\n".join(message),
    "download_url": f"{base}/data/packages/{package_name}",
    "sha256_url": f"{base}/data/packages/{package_name}.sha256",
    "size": pathlib.Path(ipa_path).stat().st_size,
    "sha256": sha256,
    "published_at": datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat(),
}
pathlib.Path(manifest_path).write_text(
    json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PYTHON
fi

# Keep only the latest successful package in the one documented delivery folder.
# Cleanup happens only after compilation, packaging, IPA checks, and version checks pass.
for existing in "$output_dir"/Seal_*.ipa "$output_dir"/Seal_*.ipa.sha256 \
                "$output_dir"/Seal-*.ipa "$output_dir"/Seal-*.ipa.sha256 \
                "$output_dir"/Seal-*.json "$output_dir"/latest.json; do
  if [[ -f "$existing" ]]; then
    rm -f "$existing"
  fi
done
if [[ "$output_dir" == "$default_output_dir" ]]; then
  for existing in "$repo_root/build"/Seal_*.ipa "$repo_root/build"/Seal_*.ipa.sha256 \
                  "$repo_root/build"/Seal-*.ipa "$repo_root/build"/Seal-*.ipa.sha256; do
    if [[ -f "$existing" ]]; then
      rm -f "$existing"
    fi
  done
fi
mv "$archive" "$final_ipa"
mv "$work_dir/$(basename "$final_checksum")" "$final_checksum"
if [[ "$generate_update_manifest" == "1" ]]; then
  mv "$work_dir/latest.json" "$final_manifest"
fi

echo "构建完成：${display_name} ${version}（构建号 ${build_number}，Release 优化）"
echo "IPA：$final_ipa"
echo "SHA-256：$final_checksum"
if [[ "$generate_update_manifest" == "1" ]]; then
  echo "更新清单：$final_manifest"
fi
