#!/usr/bin/env bash
# 构建后签名脚本：用指定 P12 + 描述文件签名 Seal.app（无扩展版）
# 用法: bash Scripts/sign-ipa.sh <unsigned.ipa> <p12> <main.mobileprovision> <output.ipa>
set -euo pipefail

UNSIGNED_IPA="${1:?usage: sign-ipa.sh unsigned.ipa p12 main.mobileprovision output.ipa}"
P12="${2:?p12 required}"
MOBILEPROVISION="${3:?main mobileprovision required}"
OUTPUT_IPA="${4:?output required}"

# 转绝对路径（脚本内会 cd 到临时目录，相对路径会失效）
UNSIGNED_IPA="$(cd "$(dirname "$UNSIGNED_IPA")" && pwd)/$(basename "$UNSIGNED_IPA")"
P12="$(cd "$(dirname "$P12")" && pwd)/$(basename "$P12")"
MOBILEPROVISION="$(cd "$(dirname "$MOBILEPROVISION")" && pwd)/$(basename "$MOBILEPROVISION")"
OUTPUT_IPA="$(cd "$(dirname "$OUTPUT_IPA")" && pwd)/$(basename "$OUTPUT_IPA")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

extract_plist() {
  local in="$1" out="$2"
  security cms -D -i "$in" > "$out" 2>/dev/null || python3 -c "
data = open('$in','rb').read()
s = data.find(b'<?xml'); e = data.find(b'</plist>')+len(b'</plist>')
open('$out','wb').write(data[s:e])
"
}

# 1. 解压未签名 IPA
echo "[sign] extracting unsigned IPA..."
mkdir -p "$WORK/extracted"
(cd "$WORK/extracted" && unzip -q "$UNSIGNED_IPA")
APP="$WORK/extracted/Payload/Seal.app"
test -d "$APP" || { echo "error: Seal.app not found"; exit 1; }

# 2. 解析主描述文件
echo "[sign] parsing main provisioning profile..."
MAIN_PLIST="$WORK/main.plist"
extract_plist "$MOBILEPROVISION" "$MAIN_PLIST"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$MAIN_PLIST" | cut -d. -f2-)
TEAM_ID=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$MAIN_PLIST")
echo "[sign] main bundle=$BUNDLE_ID team=$TEAM_ID"

# 3. 提取主 app entitlements，并把 Box 客组并入钥匙串组。
# 企业链没有 Seal 自签链的运行组保留逻辑，因此这里以描述文件为准：
# 已声明的具体组保序在前（首组可能是现有凭据默认组，不能移动），
# 只追加描述文件规则实际授权的 Box 组。描述文件没有 keychain 键或
# 没有授权客组时不虚构权限；通配模板不原样签入二进制。
MAIN_ENT="$WORK/main-entitlements.plist"
python3 - "$MAIN_PLIST" "$MAIN_ENT" "$TEAM_ID" <<'PYTHON'
import plistlib, sys

profile_path, output_path, team_id = sys.argv[1:]
with open(profile_path, "rb") as source:
    profile = plistlib.load(source)
entitlements = dict(profile.get("Entitlements") or {})
application_id = entitlements.get("application-identifier")
rules = entitlements.get("keychain-access-groups")

def authorized(group):
    if not isinstance(rules, list):
        return False
    for rule in rules:
        if not isinstance(rule, str):
            continue
        if "*" not in rule and rule == group:
            return True
        if rule.endswith("*") and group.startswith(rule[:-1]):
            return True
    return False

if isinstance(rules, list):
    groups = []
    seen = set()
    for group in rules:
        if isinstance(group, str) and "*" not in group and group not in seen:
            groups.append(group)
            seen.add(group)
    if not groups and isinstance(application_id, str) and authorized(application_id):
        groups.append(application_id)
        seen.add(application_id)
    bare = f"{team_id}.com.mjorb.seal.box.shared"
    for group in [bare] + [f"{bare}.{index}" for index in range(1, 128)]:
        if authorized(group) and group not in seen:
            groups.append(group)
            seen.add(group)
    if groups:
        entitlements["keychain-access-groups"] = groups
    else:
        entitlements.pop("keychain-access-groups", None)

with open(output_path, "wb") as output:
    plistlib.dump(entitlements, output, fmt=plistlib.FMT_XML, sort_keys=False)
PYTHON

# 4. 修改主 app bundle ID
echo "[sign] setting main CFBundleIdentifier=$BUNDLE_ID..."
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
cp "$MOBILEPROVISION" "$APP/embedded.mobileprovision"

# 5. 创建临时钥匙串并导入证书
KEYCHAIN="$WORK/sign.keychain-db"
KEYCHAIN_PASS="seal-temp-$$"
echo "[sign] creating temporary keychain..."
security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
security list-keychains -d user -s "$KEYCHAIN" "$(security list-keychains -d user | tr -d '"' | head -1)"

echo "[sign] importing signing identity (PEM)..."
security import "$P12" -k "$KEYCHAIN" -T /usr/bin/codesign 2>&1 || true

if ! security find-certificate -c "Apple Worldwide Developer Relations Certification Authority" "$KEYCHAIN" >/dev/null 2>&1; then
  curl -fsSL https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer -o "$WORK/wwdr.cer" 2>/dev/null && \
    security import "$WORK/wwdr.cer" -k "$KEYCHAIN" 2>&1 || true
fi

SIGN_IDENTITY=$(security find-identity -v -p codesigning "$KEYCHAIN" | grep -o '"[^"]*"' | head -1 | tr -d '"')
echo "[sign] signing identity: $SIGN_IDENTITY"
test -n "$SIGN_IDENTITY" || { echo "error: no codesigning identity found"; exit 1; }

# 6. 签名：框架 → 主 app
echo "[sign] signing frameworks..."
find "$APP/Frameworks" -name "*.framework" -type d 2>/dev/null | while read -r fw; do
  echo "  framework: $(basename "$fw")"
  codesign --force --sign "$SIGN_IDENTITY" --keychain "$KEYCHAIN" --timestamp=none "$fw"
done

echo "[sign] signing Seal.app..."
codesign --force --sign "$SIGN_IDENTITY" --keychain "$KEYCHAIN" \
  --entitlements "$MAIN_ENT" --timestamp=none "$APP"

# 7. 验证
echo "[sign] verifying..."
codesign --verify --deep --strict "$APP"

# 8. 打包
echo "[sign] packaging $OUTPUT_IPA..."
rm -f "$OUTPUT_IPA"
(cd "$WORK/extracted" && zip -qry "$OUTPUT_IPA" Payload)
shasum -a 256 "$OUTPUT_IPA" > "$OUTPUT_IPA.sha256"
echo "[sign] done: $OUTPUT_IPA"
