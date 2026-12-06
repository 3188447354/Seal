#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source_file="$repo_root/Server/SealUpdateAPI/ota.php"
target="${SEAL_OTA_SFTP_TARGET:-vaiifhtd@mf.iqy.im}"
remote_dir="${SEAL_OTA_SFTP_DIRECTORY:-/wwwroot}"
identity="${SEAL_OTA_SFTP_KEY:-$HOME/.ssh/seal-ota-deploy}"
endpoint="${SEAL_OTA_ENDPOINT:-https://zs.mjorb.eu.cc/ota.php}"

if [[ ! -r "$identity" ]]; then
    printf '没有部署密钥：%s。请先配置轻云 SFTP 公钥。\n' "$identity" >&2
    exit 1
fi
if [[ ! "$target" =~ ^[a-zA-Z0-9._-]+@[a-zA-Z0-9.-]+$ ||
      ! "$remote_dir" =~ ^/[a-zA-Z0-9._/-]+$ ||
      "$endpoint" != https://* ]]; then
    echo '目标必须是 SFTP 用户和主机、绝对目录及 HTTPS 地址。' >&2
    exit 1
fi
if command -v php >/dev/null 2>&1; then php -l "$source_file"; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
install -m 600 "$source_file" "$work/ota.php"
stage=".ota-stage-$(uuidgen | tr '[:upper:]' '[:lower:]').upload"
sftp_args=(-b - -o BatchMode=yes -o StrictHostKeyChecking=yes
    -o IdentitiesOnly=yes -o ConnectTimeout=10 -i "$identity" "$target")

# Keep failed uploads away from the live PHP path. OpenSSH uses posix-rename
# when the SFTP server supports it, so the replacement is atomic.
if ! (cd "$work" && sftp "${sftp_args[@]}" <<SFTP
cd $remote_dir
put ota.php $stage
rename $stage ota.php
SFTP
); then
    sftp "${sftp_args[@]}" >/dev/null 2>&1 <<SFTP || true
cd $remote_dir
-rm $stage
SFTP
    echo 'SFTP 发布失败，请检查公钥、站点目录或服务器替换权限。' >&2
    exit 1
fi

# Exercise the public ticket endpoint without printing or storing its secret.
status="$(curl --silent --show-error --max-time 20 --output "$work/reply.json" \
    --write-out '%{http_code}' --request POST "${endpoint}?type=ticket")"
if [[ "$status" != 201 ]] || ! python3 - "$work/reply.json" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding='utf-8') as stream:
    reply = json.load(stream)
if not isinstance(reply, dict) or not re.fullmatch(r'[a-f0-9]{64}', str(reply.get('ticket', ''))):
    raise SystemExit(1)
PY
then
    printf '文件已推送，线上申请授权未通过（HTTP %s）。\n' "$status" >&2
    exit 1
fi
printf 'OTA 已推送，线上一次性上传授权可用：%s\n' "$endpoint"
