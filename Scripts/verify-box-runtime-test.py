#!/usr/bin/env python3
"""Strictly validate the opt-in interpreter extension and absence of fixture frameworks."""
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
    assert set(host["ALTAppGroups"]) == {"group.com.mjorb.seal.widgets", "group.com.mjorb.seal.box"}
    allowed = {"Extensions/BoxProbeScene.appex", "Extensions/BoxLiveProcess.appex", "Extensions/Seal.appexpt"}
    observed = {"/".join(n[len(prefix):].split("/")[:2]) for n in names
                if n.startswith(prefix + "Extensions/") and n != prefix + "Extensions/"}
    assert observed == allowed, observed
    ext = plistlib.loads(read("Extensions/BoxProbeScene.appex/Info.plist"))
    assert ext["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".BoxProbeScene"
    assert ext["CFBundleExecutable"] == "BoxProbeScene"
    assert ext["ALTAppGroups"] == ["group.com.mjorb.seal.box"]
    assert ext["CFBundleShortVersionString"] == host["CFBundleShortVersionString"]
    point = plistlib.loads(read("Extensions/Seal.appexpt"))
    assert point["com.mjorb.seal.BoxProbeScene"]["EXPresentsUserInterface"]
    assert not point["com.mjorb.seal.BoxLiveProcess"].get("EXPresentsUserInterface", False)
    live = plistlib.loads(read("Extensions/BoxLiveProcess.appex/Info.plist"))
    assert live["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".BoxLiveProcess"
    assert live["CFBundleExecutable"] == "BoxLiveProcess"
    assert live["ALTAppGroups"] == ["group.com.mjorb.seal.box"]
    assert live["CFBundleShortVersionString"] == host["CFBundleShortVersionString"]
    assert len(read("Extensions/BoxLiveProcess.appex/BoxLiveProcess")) > 4096
    assert not any("BoxProbeGuest.framework/" in n or "BoxProbePlugin.framework/" in n for n in names)
    assert len(read("Extensions/BoxProbeScene.appex/BoxProbeScene")) > 4096
    assert z.testzip() is None
print("Seal Box interpreter extension/identity verified; no device execution claimed.")
