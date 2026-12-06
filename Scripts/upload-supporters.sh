#!/usr/bin/env bash
# 把赞赏后台（Server/SealUpdateAPI/supporters.php）上传到线上站点。
#
# 连接信息只从环境变量读取，不写入仓库：
#   SEAL_SUPPORTERS_URL      必填，目标文件地址，例如
#                            ftp://user@host/htdocs/supporters.php
#                            ftps://user@host/htdocs/supporters.php
#                            sftp://user@host/htdocs/supporters.php
#   SEAL_SUPPORTERS_USER     可选，URL 里没带用户名时使用
#   SEAL_SUPPORTERS_PASSWORD 可选，FTP/FTPS 不填会交互式询问；
#                            SFTP 不填则走 ssh-agent / 默认密钥
#   SEAL_SUPPORTERS_SSH_KEY  可选，SFTP 私钥路径
#   SEAL_SUPPORTERS_PUBLIC_URL
#                            可选，上传后校验的公网接口，
#                            默认 https://zs.mjorb.eu.cc/supporters.php
#
# 用法：
#   SEAL_SUPPORTERS_URL='ftp://user@host/htdocs/supporters.php' \
#   SEAL_SUPPORTERS_PASSWORD='******' ./Scripts/upload-supporters.sh
#
#   ./Scripts/upload-supporters.sh --check     # 只校验线上接口
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
file="$root/Server/SealUpdateAPI/supporters.php"
public_url="${SEAL_SUPPORTERS_PUBLIC_URL:-https://zs.mjorb.eu.cc/supporters.php}"

usage() {
  cat <<'TXT'
赞赏后台上传脚本

必需：
  SEAL_SUPPORTERS_URL      目标文件地址（ftp/ftps/sftp），例如
                           ftp://user@host/htdocs/supporters.php

可选：
  SEAL_SUPPORTERS_USER     URL 未带用户名时使用
  SEAL_SUPPORTERS_PASSWORD FTP/FTPS 密码（不填会提示输入）
  SEAL_SUPPORTERS_SSH_KEY  SFTP 私钥路径
  SEAL_SUPPORTERS_PUBLIC_URL
                           上传后校验的线上接口地址
                           （默认 https://zs.mjorb.eu.cc/supporters.php）

参数：
  --check   只校验线上接口是否已带 carousel_style，不上传
  --help    显示本说明
TXT
}

check_only=false
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --check) check_only=true ;;
  "") ;;
  *) echo "未知参数：$1"; usage; exit 1 ;;
esac

verify_online() {
  echo "校验线上接口：$public_url"
  # 站点 WAF 会重置没有浏览器 UA 的请求，这里带一个常见 UA。
  local ua='Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15'
  for attempt in 1 2 3 4 5; do
    body="$(curl -fsS --http1.1 --max-time 20 -A "$ua" -H 'Accept: application/json' \
      "$public_url?t=$(date +%s)" || true)"
    if [[ "$body" == *'"carousel_style"'* ]]; then
      echo "校验通过：线上接口已包含 carousel_style"
      return 0
    fi
    sleep 3
  done
  echo "警告：线上接口暂未看到 carousel_style。可能仍在 CDN 缓存，请稍后重试；" >&2
  echo "      或确认目标路径是否覆盖了正确的 supporters.php。" >&2
  return 2
}

if [[ "$check_only" == true ]]; then
  verify_online
  exit $?
fi

if [[ ! -f "$file" ]]; then
  echo "找不到本地文件：$file" >&2
  exit 1
fi

target="${SEAL_SUPPORTERS_URL:-}"
if [[ -z "$target" ]]; then
  echo "缺少 SEAL_SUPPORTERS_URL。" >&2
  usage
  exit 1
fi

case "$target" in
  ftp://*|ftps://*|sftp://*) ;;
  *) echo "SEAL_SUPPORTERS_URL 只支持 ftp://、ftps://、sftp://" >&2; exit 1 ;;
esac

password="${SEAL_SUPPORTERS_PASSWORD:-}"
key="${SEAL_SUPPORTERS_SSH_KEY:-}"
curl_args=(--fail --show-error --silent --connect-timeout 20 --max-time 180)

# 用户名：优先用显式环境变量，否则由 URL 自带。
user="${SEAL_SUPPORTERS_USER:-}"
if [[ -z "$password" && "$target" != sftp://* ]]; then
  read -r -s -p "上传密码（直接回车则不带密码）: " password
  echo
fi
if [[ -n "$password" ]]; then
  if [[ -n "$user" ]]; then
    curl_args+=(--user "$user:$password")
  elif [[ "$target" =~ ^[a-z]+://([^@/]+)@ ]]; then
    curl_args+=(--user "${BASH_REMATCH[1]}:$password")
  else
    echo "缺少 SEAL_SUPPORTERS_USER（URL 未带用户名）。" >&2
    exit 1
  fi
fi

if [[ "$target" == sftp://* && -n "$key" ]]; then
  curl_args+=(--key "$key")
fi
if [[ "$target" == ftp://* ]]; then
  curl_args+=(--ftp-create-dirs)
fi

echo "上传：$file"
echo "目标：$target"
curl "${curl_args[@]}" -T "$file" "$target"
echo "上传完成。"

verify_online
