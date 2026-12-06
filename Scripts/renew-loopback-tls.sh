#!/usr/bin/env bash
set -euo pipefail

cert_home="${SEAL_ACME_HOME:-$HOME/.seal-ota-deploy}"
hostname=install-loop.mjorb.eu.cc
acme="$cert_home/acme-client/acme.sh"
credentials="$cert_home/cloudflare.ini"
zone_file="$cert_home/cloudflare-zone-id"
output="$cert_home/SealLoopbackTLS.json"
umask 077

if [[ ! -r "$acme" || ! -r "$credentials" || ! -r "$zone_file" ]]; then
    echo '需要 ACME 客户端和专用的 Cloudflare DNS 凭据。' >&2
    exit 1
fi
if [[ "$(stat -f '%Lp' "$credentials")" != 600 ]]; then
    echo 'Cloudflare 凭据文件权限必须为 600。' >&2
    exit 1
fi
CF_Token="$(sed -n 's/^dns_cloudflare_api_token = //p' "$credentials")"
CF_Zone_ID="$(cat "$zone_file")"
[[ -n "$CF_Token" && -n "$CF_Zone_ID" ]]
export CF_Token CF_Zone_ID
acme_home="$cert_home/acme-state"
install -d -m 700 "$acme_home"
# Prefer IPv4 because this Mac cannot reliably reach the CA over IPv6.
transport="$(mktemp -d "$cert_home/transport.XXXXXX")"
trap 'rm -rf "$transport"' EXIT
cat > "$transport/curl" <<'CURL'
#!/bin/sh
exec /usr/bin/curl -4 --http1.1 --connect-timeout 10 --max-time 35 "$@"
CURL
chmod 700 "$transport/curl"
export PATH="$transport:$PATH"
issue_status=0
bash "$acme" --home "$(dirname "$acme")" --config-home "$acme_home" \
    --cert-home "$acme_home/certs" --server letsencrypt --issue --dns dns_cf \
    --keylength ec-256 --dnssleep 45 -d "$hostname" || issue_status=$?
unset CF_Token CF_Zone_ID
if [[ "$issue_status" != 0 && "$issue_status" != 2 ]]; then exit "$issue_status"; fi
live="$acme_home/certs/${hostname}_ecc"
openssl x509 -in "$live/$hostname.cer" -noout -checkend 86400 >/dev/null
chain_sha="$(shasum -a 256 "$live/fullchain.cer" | awk '{print $1}')"
if [[ -s "$output" && -s "$cert_home/loopback-chain.sha256" ]] &&
   [[ "$chain_sha" == "$(cat "$cert_home/loopback-chain.sha256")" ]]; then
    exit 0
fi
work="$(mktemp -d "$cert_home/export.XXXXXX")"
trap 'rm -rf "$work" "$transport"' EXIT
openssl rand -hex 24 > "$work/password"
openssl pkcs12 -export -in "$live/$hostname.cer" -inkey "$live/$hostname.key" \
    -certfile "$live/ca.cer" -passout "file:$work/password" -out "$work/identity.p12"
python3 - "$work" "$hostname" <<'PY'
from pathlib import Path
import base64, json, sys
root = Path(sys.argv[1])
payload = {
    'hostname': sys.argv[2],
    'p12': base64.b64encode((root / 'identity.p12').read_bytes()).decode('ascii'),
    'password': (root / 'password').read_text().strip(),
}
(root / 'SealLoopbackTLS.json').write_text(json.dumps(payload) + '\n')
PY
mv -f "$work/SealLoopbackTLS.json" "$output"
printf '%s\n' "$chain_sha" > "$cert_home/loopback-chain.sha256"
printf '已生成回环证书配置：%s\n' "$output"
