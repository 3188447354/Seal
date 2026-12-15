#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$repo_root/Scripts/lib/release-config.sh"
version="$(seal_release_version "$repo_root")"

if [[ $# -gt 1 ]]; then
  echo "用法：bash Scripts/verify-ipa.sh [Seal-${version}-<SHA前12位>.ipa 路径]" >&2
  exit 2
fi
if [[ $# -eq 1 ]]; then
  ipa="$1"
else
  shopt -s nullglob
  candidates=("$repo_root/build/Seal 更新包/Seal-${version}-"*.ipa)
  if [[ ${#candidates[@]} -ne 1 ]]; then
    echo "需要在 build/Seal 更新包 中恰好有一个 IPA；当前找到 ${#candidates[@]} 个。" >&2
    exit 1
  fi
  ipa="${candidates[0]}"
fi
if [[ ! -f "$ipa" ]]; then
  echo "找不到 IPA：$ipa" >&2
  exit 1
fi
ipa_name="$(basename "$ipa")"
if [[ ! "$ipa_name" =~ ^Seal-${version}-[0-9a-f]{12}\.ipa$ ]]; then
  echo "IPA 必须使用当前版本和 SHA-256 前 12 位命名；收到：$ipa_name" >&2
  exit 1
fi
checksum_file="$ipa.sha256"
if [[ ! -s "$checksum_file" ]]; then
  echo "缺少 SHA-256 校验文件：$checksum_file" >&2
  exit 1
fi
if ! (cd "$(dirname "$ipa")" && shasum -a 256 -c "$(basename "$checksum_file")" >/dev/null); then
  echo "IPA 与 SHA-256 校验值不匹配：$ipa_name" >&2
  exit 1
fi
filename_sha="${ipa_name#Seal-${version}-}"
filename_sha="${filename_sha%.ipa}"
actual_sha="$(shasum -a 256 "$ipa" | awk '{print $1}')"
if [[ "${actual_sha:0:12}" != "$filename_sha" ]]; then
  echo "IPA 文件名中的哈希与文件内容不匹配：$ipa_name" >&2
  exit 1
fi

entries="$(unzip -Z1 "$ipa")"

grep -q '^Payload/Seal.app/Info.plist$' <<<"$entries"
for library in libCoreADI.so libstoreservicescore.so; do
  if ! grep -Fxq "Payload/Seal.app/Anisette/$library" <<<"$entries"; then
    echo "::error::Required Anisette library is missing from IPA: $library" >&2
    exit 1
  fi
done
# Box 一期客运行时注入库（2026-12-14）：`TweakLoader.dylib` 必须随包嵌入
# `Seal.app/Frameworks/`，客应用靠它注入运行时钩子；缺了 Box 整体起不来，
# 而且这种缺失不编译失败、只在真机点开客应用时才暴露 ⇒ 在这里正面要求存在。
# ⚠️ 这不放宽下面对实验性 BoxProbe framework 的拒绝：放行的只有这一条确切路径。
if ! grep -Fxq "Payload/Seal.app/Frameworks/TweakLoader.dylib" <<<"$entries"; then
  echo "::error::Required TweakLoader library is missing from IPA: Frameworks/TweakLoader.dylib" >&2
  exit 1
fi
# 嵌入式扩展：**白名单**，不是「一律不许」。
#
# Seal 必须包含配对码 Live Activity 与企业版专用的 SealTunnel Packet Tunnel。
#
# 直接把守卫删掉会丢掉它真正要保的东西：「别让任意/意外的扩展混进发布包」。
# 任何未列入白名单的 `.appex` 仍然拒收。
#
# ⚠️ 两个必须写对的地方（2026-10-16 两轮实测各踩一个）：
#   ① `unzip -Z1` 会把**目录本身**也列为条目 ⇒ 要放行 `PlugIns/` 这一级，
#      否则报 `Unexpected app extension in Seal IPA: Payload/Seal.app/PlugIns/`，
#      那是守卫自己的误报。
#   ② 放行 `PlugIns/` **只能是精确匹配那一条目录条目**，不能当成前缀 ——
#      写成前缀会把 `PlugIns/Evil.appex/…` 一起放进来，让守卫比原来更弱。
allowed_exact=(
  "Payload/Seal.app/PlugIns/"
  "Payload/Seal.app/PlugIns/SealLiveActivity.appex/"
  "Payload/Seal.app/PlugIns/SealTunnel.appex/"
  "Payload/Seal.app/PlugIns/BoxLiveProcess.appex/"
)
allowed_prefixes=(
  "Payload/Seal.app/PlugIns/SealLiveActivity.appex/"
  "Payload/Seal.app/PlugIns/SealTunnel.appex/"
  "Payload/Seal.app/PlugIns/BoxLiveProcess.appex/"
)
if grep -q '^Payload/Seal\.app/PlugIns/' <<<"$entries"; then
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    allowed=0
    for exact in "${allowed_exact[@]}"; do
      [[ "$entry" == "$exact" ]] && { allowed=1; break; }
    done
    if [[ "$allowed" -ne 1 ]]; then
      for prefix in "${allowed_prefixes[@]}"; do
        if [[ "$entry" == "$prefix"* ]]; then
          allowed=1
          break
        fi
      done
    fi
    if [[ "$allowed" -ne 1 ]]; then
      echo "Unexpected app extension in Seal IPA: $entry" >&2
      exit 1
    fi
  done < <(grep '^Payload/Seal\.app/PlugIns/' <<<"$entries")
  for extension in SealLiveActivity SealTunnel BoxLiveProcess; do
    extension_path="Payload/Seal.app/PlugIns/${extension}.appex"
    extension_prefix="${extension_path}/"
    if ! grep -q "^${extension_prefix}" <<<"$entries"; then
      echo "Seal IPA is missing required extension: ${extension}.appex" >&2
      exit 1
    fi
    if ! grep -Fxq "${extension_path}/Info.plist" <<<"$entries"; then
      echo "${extension}.appex is missing Info.plist" >&2
      exit 1
    fi
    info_dir="$(mktemp -d)"
    trap 'rm -rf "$info_dir"' EXIT
    unzip -p "$ipa" Payload/Seal.app/Info.plist > "$info_dir/main.plist"
    unzip -p "$ipa" "${extension_path}/Info.plist" > "$info_dir/extension.plist"
    main_version="$(plutil -extract CFBundleShortVersionString raw "$info_dir/main.plist")"
    extension_version="$(plutil -extract CFBundleShortVersionString raw "$info_dir/extension.plist")"
    main_build="$(plutil -extract CFBundleVersion raw "$info_dir/main.plist")"
    extension_build="$(plutil -extract CFBundleVersion raw "$info_dir/extension.plist")"
    extension_point="$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$info_dir/extension.plist")"
    executable="$(plutil -extract CFBundleExecutable raw "$info_dir/extension.plist")"
    if [[ "$main_version" != "$extension_version" || "$main_build" != "$extension_build" ]]; then
      echo "Seal and ${extension} versions must match (main: $main_version/$main_build; extension: $extension_version/$extension_build)" >&2
      exit 1
    fi
    if [[ "$main_version" != "$version" ]]; then
      echo "IPA version $main_version does not match Config/Version.xcconfig ($version)" >&2
      exit 1
    fi
    if ! grep -Fxq "${extension_path}/${executable}" <<<"$entries"; then
      echo "${extension}.appex is missing its executable: ${executable}" >&2
      exit 1
    fi
    expected_point="com.apple.widgetkit-extension"
    [[ "$extension" == "SealTunnel" ]] && expected_point="com.apple.networkextension.packet-tunnel"
    [[ "$extension" == "BoxLiveProcess" ]] && expected_point="com.apple.ar.viewer"
    if [[ "$extension_point" != "$expected_point" ]]; then
      echo "${extension}.appex has an invalid NSExtensionPointIdentifier: $extension_point" >&2
      exit 1
    fi
  done
  if ! grep -Fxq "Payload/Seal.app/PlugIns/SealLiveActivity.appex/Assets.car" <<<"$entries"; then
    echo "SealLiveActivity.appex is missing its compiled asset catalog" >&2
    exit 1
  fi
fi
if grep -Eqi '\.(p12|pfx|p8|key|mobileprovision)$|PairingFile\.plist$|Auth\.json$|SealLoopbackTLS\.json$' <<<"$entries"; then
  echo "Sensitive signing material found in IPA" >&2
  exit 1
fi

if grep -Eq "^Payload/Seal\\.app/(Extensions/|Frameworks/BoxProbe(Guest|Plugin)\\.framework/)" <<<"$entries"; then
  echo "Experimental Box runtime is forbidden in a standard distribution IPA" >&2
  exit 1
fi

python3 "$repo_root/Scripts/audit-release-ipa.py" "$ipa"

mkdir -p "$repo_root/build"
unzip -p "$ipa" Payload/Seal.app/Info.plist > "$repo_root/build/Seal-Info.plist"
plutil -lint "$repo_root/build/Seal-Info.plist"

echo "Unsigned IPA verification passed (SealLiveActivity, SealTunnel, TweakLoader.dylib only)."
