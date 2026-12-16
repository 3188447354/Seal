#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$repo_root/Scripts/lib/release-config.sh"
version="$(seal_release_version "$repo_root")"
build_number="$(seal_build_number "$repo_root")"
# 显示名期望与打包脚本同一口径：测试包默认「Seal 测试版」，正式包默认
# 「Seal」，两者都可被对应环境变量覆盖。单独运行本脚本验测试包时须带
# SEAL_TEST_VERSION（版本号校验本来也依赖它），显示名随之对齐。
if [[ -n "${SEAL_TEST_VERSION:-}" ]]; then
  expected_display_name="${SEAL_TEST_DISPLAY_NAME:-Seal 测试版}"
else
  expected_display_name="${SEAL_DISPLAY_NAME:-Seal}"
fi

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

# plist 字段读取：键缺失时输出空串而不是让 set -e 直接退出，
# 这样「应为某值」与「应缺失」两种断言都能给出带字段名的报错。
plist_value() {
  local value
  value="$(plutil -extract "$2" raw "$1" 2>/dev/null)" || value=""
  case "$value" in
    *"Could not extract value"*) value="" ;;
  esac
  printf '%s' "$value"
}
require_plist_value() {
  local label="$1" file="$2" key="$3" expected="$4" actual
  actual="$(plist_value "$file" "$key")"
  if [[ "$actual" != "$expected" ]]; then
    echo "${label} ${key} must be '${expected}'; found '${actual}'" >&2
    exit 1
  fi
}

if ! grep -Fxq 'Payload/Seal.app/Info.plist' <<<"$entries"; then
  echo "Seal.app is missing Info.plist" >&2
  exit 1
fi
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
# 份数也必须恰好一份（审计 79）：根目录曾同时躺一份副本，外部签名器签的包
# 两份都在，将来两份版本不一致时排查极难 ⇒ 任何位置的第二份都拒收。
tweak_loader_count="$(grep -Ec '^Payload/Seal\.app/(.*/)?TweakLoader\.dylib$' <<<"$entries" || true)"
tweak_loader_count="${tweak_loader_count//[[:space:]]/}"
if [[ "$tweak_loader_count" != "1" ]] \
  || ! grep -Fxq "Payload/Seal.app/Frameworks/TweakLoader.dylib" <<<"$entries"; then
  echo "::error::IPA must contain exactly one TweakLoader.dylib, at Frameworks/TweakLoader.dylib; found ${tweak_loader_count} copies:" >&2
  grep -E '^Payload/Seal\.app/(.*/)?TweakLoader\.dylib$' <<<"$entries" >&2 || true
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
#
# ⚠️ 三个扩展是**无条件必需**（审计 36）：整块检查不得再包在
# 「PlugIns/ 存在才查」的条件里 —— 整个 PlugIns 目录缺失时条件为假、
# 三个 appex 的存在性检查被整段跳过，无扩展的包照样通过交付。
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
done < <(grep '^Payload/Seal\.app/PlugIns/' <<<"$entries" || true)

info_dir="$(mktemp -d)"
trap 'rm -rf "$info_dir"' EXIT
unzip -p "$ipa" Payload/Seal.app/Info.plist > "$info_dir/main.plist"

# 四包元数据断言（审计 80）：单独运行本脚本也必须查 bundle ID / 显示名 /
# 版本 / 构建号 / PrincipalClass，不能只靠打包脚本事后补查。bundle ID 必须是
# 规范 ID —— 带 team 后缀的 appex ID 会让真机多任务静默失败、回退经典模式。
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleIdentifier "com.mjorb.seal"
require_plist_value "Seal.app" "$info_dir/main.plist" SealOriginalBundleIdentifier "com.mjorb.seal"
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleName "Seal"
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleDisplayName "$expected_display_name"
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleExecutable "Seal"
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleShortVersionString "$version"
require_plist_value "Seal.app" "$info_dir/main.plist" CFBundleVersion "$build_number"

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
  case "$extension" in
    SealLiveActivity)
      expected_id="com.mjorb.seal.LiveActivity"
      expected_point="com.apple.widgetkit-extension"
      expected_principal=""
      expected_extension_display=""
      ;;
    SealTunnel)
      expected_id="com.mjorb.seal.SealTunnel"
      expected_point="com.apple.networkextension.packet-tunnel"
      expected_principal="SealTunnel.SealPacketTunnelProvider"
      expected_extension_display=""
      ;;
    BoxLiveProcess)
      expected_id="com.mjorb.seal.BoxLiveProcess"
      expected_point="com.apple.ar.viewer"
      expected_principal="BoxLiveProcessHandler"
      expected_extension_display="BoxLiveProcess"
      ;;
  esac
  unzip -p "$ipa" "${extension_path}/Info.plist" > "$info_dir/extension.plist"
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" CFBundleIdentifier "$expected_id"
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" CFBundleName "$extension"
  # LiveActivity / SealTunnel 的 Info.plist 没有 CFBundleDisplayName 键，
  # 显示名回退 CFBundleName（上面已断言）；若将来出现该键，必须与产品名一致。
  # BoxLiveProcess 显式声明了显示名，要求精确相等。
  extension_display="$(plist_value "$info_dir/extension.plist" CFBundleDisplayName)"
  if [[ -n "$expected_extension_display" ]]; then
    if [[ "$extension_display" != "$expected_extension_display" ]]; then
      echo "${extension}.appex CFBundleDisplayName must be '${expected_extension_display}'; found '${extension_display}'" >&2
      exit 1
    fi
  elif [[ -n "$extension_display" && "$extension_display" != "$extension" ]]; then
    echo "${extension}.appex CFBundleDisplayName must be absent or '${extension}'; found '${extension_display}'" >&2
    exit 1
  fi
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" CFBundleExecutable "$extension"
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" CFBundleShortVersionString "$version"
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" CFBundleVersion "$build_number"
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" \
    NSExtension.NSExtensionPointIdentifier "$expected_point"
  # PrincipalClass：SealTunnel / BoxLiveProcess 必须精确命中；
  # LiveActivity 是 widget 扩展、无此键，要求缺失（空串）。
  require_plist_value "${extension}.appex" "$info_dir/extension.plist" \
    NSExtension.NSExtensionPrincipalClass "$expected_principal"
  if ! grep -Fxq "${extension_path}/${extension}" <<<"$entries"; then
    echo "${extension}.appex is missing its executable: ${extension}" >&2
    exit 1
  fi
done
if ! grep -Fxq "Payload/Seal.app/PlugIns/SealLiveActivity.appex/Assets.car" <<<"$entries"; then
  echo "SealLiveActivity.appex is missing its compiled asset catalog" >&2
  exit 1
fi
if grep -Eqi '\.(p12|pfx|p8|key|mobileprovision)$|PairingFile\.plist$|Auth\.json$|SealLoopbackTLS\.json$' <<<"$entries"; then
  echo "Sensitive signing material found in IPA" >&2
  exit 1
fi

if grep -Eq "^Payload/Seal\\.app/(Extensions/|Frameworks/BoxProbe(Guest|Plugin)\\.framework/)" <<<"$entries"; then
  echo "Experimental Box runtime is forbidden in a standard distribution IPA" >&2
  exit 1
fi

# audit 同时查四包 Mach-O 存在性（含 BoxLiveProcess，审计 36）与代码签名里
# 种子 entitlements 是否齐全（主 App 129 组、BoxLiveProcess 128 组 +
# increased-memory、SealTunnel packet-tunnel、LiveActivity App Group）。
python3 "$repo_root/Scripts/audit-release-ipa.py" "$ipa"

mkdir -p "$repo_root/build"
unzip -p "$ipa" Payload/Seal.app/Info.plist > "$repo_root/build/Seal-Info.plist"
plutil -lint "$repo_root/build/Seal-Info.plist"

echo "Unsigned IPA verification passed (SealLiveActivity, SealTunnel, BoxLiveProcess, TweakLoader.dylib only)."
