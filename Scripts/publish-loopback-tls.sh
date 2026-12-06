#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cert_home="${SEAL_ACME_HOME:-$HOME/.seal-ota-deploy}"
bash "$repo_root/Scripts/renew-loopback-tls.sh"
python3 - "$cert_home" <<'PY'
from pathlib import Path
import re, subprocess, sys
folder = Path(sys.argv[1])
config = (folder / 'seal-ota-config.php').read_text()
match = re.search(r"'upload_token'\s*=>\s*'([a-zA-Z0-9_-]{32,150})'", config)
if not match:
    raise SystemExit('Cannot read existing deployment authorization')
path = folder / 'SealLoopbackTLS.json'
payload = path.read_bytes()
feed = 'https://zs.mjorb.eu.cc/seal-loopback-tls.json'
def published():
    result = subprocess.run([
        'curl', '-4', '--http1.1', '--fail', '--silent', '--show-error',
        '--max-time', '15', '--header', 'Cache-Control: no-cache', feed
    ], capture_output=True)
    return result.stdout if result.returncode == 0 else None

if published() == payload:
    print('Online loopback identity is current')
    raise SystemExit(0)
reply = subprocess.run([
    'curl', '--http1.1', '--silent', '--show-error', '--max-time', '20',
    '--config', '-', '--request', 'PUT', '--header', 'Content-Type: application/json',
    '--data-binary', '@' + str(path), '--write-out', '\n%{http_code}',
    'https://zs.mjorb.eu.cc/loopback-cert-publish.php',
], input=f'header = "Authorization: Bearer {match[1]}"\n', text=True, capture_output=True)
status = reply.stdout.rsplit('\n', 1)[-1]
if reply.returncode or status != '201':
    raise SystemExit(f'Certificate publish unavailable (HTTP {status or "000"})')
if published() != payload:
    raise SystemExit('Public feed does not match the published file')
print('Public loopback identity published and verified')
PY
