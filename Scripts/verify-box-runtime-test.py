#!/usr/bin/env python3
"""Strictly validate the *test* extension set, host identity and its fixtures."""
import plistlib
import sys
import zipfile
from pathlib import Path
path = Path(sys.argv[1])
prefix = "Payload/Seal.app/"
with zipfile.ZipFile(path) as z:
    names = z.namelist()
    def read(relative):
        return z.read(prefix + relative)
    host = plistlib.loads(read("Info.plist"))
    assert host["CFBundleIdentifier"] == "com.mjorb.seal"
    assert host["CFBundleDisplayName"] == "Seal Box 测试版"
    assert host["MinimumOSVersion"] == "26.2"
    allowed = {"Extensions/BoxProbeScene.appex", "Extensions/Seal.appexpt"}
    observed = {"/".join(n[len(prefix):].split("/")[:2]) for n in names
                if n.startswith(prefix + "Extensions/") and n != prefix + "Extensions/"}
    assert observed == allowed, observed
    ext = plistlib.loads(read("Extensions/BoxProbeScene.appex/Info.plist"))
    assert ext["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".BoxProbeScene"
    assert ext["CFBundleExecutable"] == "BoxProbeScene"
    assert ext["CFBundleShortVersionString"] == host["CFBundleShortVersionString"]
    point = plistlib.loads(read("Extensions/Seal.appexpt"))
    assert point["com.mjorb.seal.BoxProbeScene"]["EXPresentsUserInterface"]
    for name in ("BoxProbeGuest", "BoxProbePlugin"):
        info = plistlib.loads(read(f"Frameworks/{name}.framework/Info.plist"))
        assert info["CFBundleExecutable"] == name
        assert info["CFBundleIdentifier"] == "com.mjorb.seal." + name
        assert len(read(f"Frameworks/{name}.framework/{name}")) > 4096
    assert len(read("Extensions/BoxProbeScene.appex/BoxProbeScene")) > 4096
    assert z.testzip() is None
print("Seal Box test-only extension/fixtures/identity verified; no device execution claimed.")
