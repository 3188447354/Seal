#!/usr/bin/env python3
"""Serve a local Home Screen handoff probe without changing the installed Seal app."""

import argparse
import html
import json
import re
import ssl
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit
from uuid import UUID


# Existing routes. The source route carries no source URL, so it never adds one.
TARGETS = {
    "a": ("Seal 测试 A", "seal://signing-widget"),
    "b": ("Seal 测试 B", "seal://add-source"),
}


def document(title, body, script=""):
    return f"""<!doctype html>
<html lang="zh-Hans">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="apple-mobile-web-app-capable" content="yes">
<title>{html.escape(title)}</title>
<style>
  body {{ font: 17px -apple-system, system-ui; max-width: 32rem; margin: 3rem auto; padding: 0 1.25rem; }}
  a {{ color: #0062c4; }}
</style>
<main>{body}</main>
{script}
</html>"""


def index_page():
    links = "".join(
        f'<li><a href="/{key}">{label}</a></li>' for key, (label, _) in TARGETS.items()
    )
    return document(
        "Seal 桌面入口测试",
        "<h1>Seal 桌面入口测试</h1>"
        "<p>请用 iPhone 的 Safari 分别打开 A 和 B，再用「添加到主屏幕」保存。</p>"
        f"<ul>{links}</ul>"
        '<form id="package"><label for="link">容器测试链接</label> '
        '<input id="link" placeholder="seal://container/…" required> '
        '<button>打开测试页</button><p id="link-error" role="status"></p></form>'
        "<p>从主屏幕点图标后，如果仍停在测试页，请记录是否出现了系统提示，以及是否需要再点「打开 Seal」。</p>",
        r"""<script>
document.getElementById("package").addEventListener("submit", event => {
    event.preventDefault();
    const value = document.getElementById("link").value.trim();
    const match = /^seal:\/\/container\/([a-f0-9-]{36})$/i.exec(value);
    if (match) location.assign("/app/" + match[1].toLowerCase());
    else document.getElementById("link-error").textContent = "请粘贴从容器分享的测试链接。";
});
</script>""",
    )


def launch_page(title, destination):
    body = (
        f'<h1>{title}</h1><p id="status">请先在 Safari 中将这一页添加到主屏幕。</p>'
        f'<p><a href="{html.escape(destination, quote=True)}">打开 Seal</a></p>'
    )
    script = f"""<script>
const isHomeScreen = navigator.standalone === true ||
    matchMedia("(display-mode: standalone)").matches;
if (isHomeScreen) {{
    document.getElementById("status").textContent = "正在尝试打开 Seal…";
    location.assign({json.dumps(destination)});
    setTimeout(() => {{
        document.getElementById("status").textContent = "如果还停在此页，请记录为未验证一键直达。";
    }}, 2000);
}}
</script>"""
    return document(title, body, script)


class ProbeHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/":
            page = index_page()
        elif match := re.fullmatch(r"/([ab])", path):
            page = launch_page(*TARGETS[match[1]])
        elif match := re.fullmatch(r"/app/([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})", path):
            app_id = UUID(match[1])
            page = launch_page("Seal 容器测试", f"seal://container/{app_id}")
        else:
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        content = page.encode("utf-8")
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def log_message(self, *_):
        # The probe never logs client addresses or transfers app data.
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1", help="Mac's local network address for iPhone testing")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--cert", help="Optional device-trusted TLS certificate chain (PEM)")
    parser.add_argument("--key", help="Private key for the optional TLS certificate (PEM)")
    args = parser.parse_args()
    if bool(args.cert) != bool(args.key):
        parser.error("--cert and --key must be used together")
    with ThreadingHTTPServer((args.bind, args.port), ProbeHandler) as server:
        scheme = "http"
        if args.cert:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(args.cert, args.key)
            server.socket = context.wrap_socket(server.socket, server_side=True)
            scheme = "https"
        print(f"{scheme}://{args.bind}:{server.server_port}/", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
