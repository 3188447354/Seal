#!/usr/bin/env python3
"""Create two offline app packages for testing the Seal container."""

import argparse
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def create_package(output, app_id, name, content, script):
    page = f"""<!doctype html>
<html lang="zh-Hans">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{name}</title>
<style>
  html {{ color-scheme: light dark; font: 17px -apple-system, system-ui; }}
  main {{ max-width: 42rem; margin: 2rem auto; padding: 0 1rem; }}
  textarea {{ box-sizing: border-box; width: 100%; min-height: 9rem; }}
  button, textarea {{ font: inherit; padding: .6rem; }}
</style>
<main>
  <h1>{name}</h1>
  {content}
  <p id="status" role="status"></p>
</main>
<script type="module">
const status = document.querySelector("#status");
async function save(value) {{
  try {{
    await SealStorage.set("value", value);
    status.textContent = "已保存";
  }} catch {{
    status.textContent = "保存失败";
  }}
}}
try {{
  const value = await SealStorage.get("value");
  {script}
}} catch {{
  status.textContent = "读取失败";
}}
</script>
</html>"""
    with ZipFile(output / f"{app_id}.zip", "w", ZIP_DEFLATED) as archive:
        archive.writestr("manifest.json", json.dumps({"id": app_id, "name": name, "version": "1.0"}))
        archive.writestr("index.html", page)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    create_package(
        args.output, "seal.example.notes", "笔记",
        '<textarea id="notes" aria-label="笔记"></textarea>',
        """
  const field = document.querySelector("#notes");
  field.value = value ?? "";
  field.addEventListener("input", () => { void save(field.value); });
""",
    )
    create_package(
        args.output, "seal.example.counter", "计数",
        '<p><output id="count"></output></p><button id="add">加一</button>',
        """
  const count = document.querySelector("#count");
  count.value = Number(value ?? 0);
  document.querySelector("#add").addEventListener("click", () => {
    count.value = Number(count.value) + 1;
    void save(count.value);
  });
""",
    )


if __name__ == "__main__":
    main()
