#!/usr/bin/env python3
"""Report release IPA size and reject coverage instrumentation in bundled Mach-O files.

Also asserts the four shipped executables (main app + three appex) are present
as valid Mach-O and carry their seeded entitlements in the code signature:
external signers read capability requests from the Mach-O, so a package whose
BoxLiveProcess.appex is missing, not Mach-O, or unseeded must fail here rather
than silently lose increased-memory / App Group / the 128 Box keychain groups
on device.
"""

import plistlib
import re
import struct
import sys
import zipfile
from pathlib import Path


MACH_HEADERS = {
    b"\xce\xfa\xed\xfe": ("<", False),
    b"\xcf\xfa\xed\xfe": ("<", True),
    b"\xfe\xed\xfa\xce": (">", False),
    b"\xfe\xed\xfa\xcf": (">", True),
}
FAT_HEADERS = {
    b"\xca\xfe\xba\xbe": (">", False),
    b"\xca\xfe\xba\xbf": (">", True),
    b"\xbe\xba\xfe\xca": ("<", False),
    b"\xbf\xba\xfe\xca": ("<", True),
}
# All three appex are required, BoxLiveProcess included: omitting it here let a
# package with no (or a non-Mach-O) BoxLiveProcess executable pass delivery.
REQUIRED = {"Seal", "PlugIns/SealTunnel.appex/SealTunnel", "PlugIns/SealLiveActivity.appex/SealLiveActivity",
            "PlugIns/BoxLiveProcess.appex/BoxLiveProcess", "Frameworks/TweakLoader.dylib"}
APP_PREFIX = "Payload/Seal.app/"
SOURCE_PATH = re.compile(rb"(?:/Users/|/home/|/private/var/folders/)[^\x00\r\n]{1,512}?\.(?:swift|cpp|mm|rs|m|c|h)\x00")

LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_ENTITLEMENTS = 0xFADE7171
CSSLOT_ENTITLEMENTS = 5

WIDGETS_APP_GROUP = "group.com.mjorb.seal.widgets"
# The 128 Box keychain groups, in seeded order (suffix after the team segment).
BOX_KEYCHAIN_SUFFIXES = ["com.mjorb.seal.box.shared"] + [
    f"com.mjorb.seal.box.shared.{index}" for index in range(1, 128)
]
# Seeded-entitlement expectations per executable. ``keychain`` is "seal" for the
# main app (its own group first, then the 128 Box groups) and "box" for
# BoxLiveProcess (exactly the 128 Box groups, never Seal's own group).
SEED_EXPECTATIONS = {
    # dns_settings: wd 蜂窝安装 DNS 种子（networkextension=dns-settings），
    # 与 128 个 Box 钥匙串组同在主 App 种子里，缺一即红。
    "Seal": {"app_group": True, "keychain": "seal", "dns_settings": True},
    "PlugIns/SealLiveActivity.appex/SealLiveActivity": {"app_group": True},
    "PlugIns/SealTunnel.appex/SealTunnel": {"networkextension": True},
    "PlugIns/BoxLiveProcess.appex/BoxLiveProcess": {
        "app_group": True, "keychain": "box", "increased_memory": True,
    },
}


def slices(data):
    header = FAT_HEADERS.get(data[:4])
    if header is None:
        yield memoryview(data)
        return
    endian, wide = header
    count, = struct.unpack_from(endian + "I", data, 4)
    stride = 32 if wide else 20
    if not 0 < count <= (len(data) - 8) // stride:
        raise ValueError("invalid universal header")
    for index in range(count):
        offset, length = struct.unpack_from(endian + ("QQ" if wide else "II"), data, 16 + stride * index)
        if offset + length > len(data):
            raise ValueError("invalid universal slice")
        yield memoryview(data)[offset:offset + length]


def parse_entitlements(data, offset, size):
    """Return the entitlements dict from a code-signature superblob, or None."""
    if size < 12 or offset + size > len(data):
        raise ValueError("invalid code signature range")
    blob = bytes(data[offset:offset + size])
    magic, length, count = struct.unpack_from(">III", blob, 0)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE or not 12 <= length <= size:
        raise ValueError("invalid code signature superblob")
    if count > (length - 12) // 8:
        raise ValueError("invalid code signature index")
    for index in range(count):
        slot, blob_offset = struct.unpack_from(">II", blob, 12 + 8 * index)
        if slot != CSSLOT_ENTITLEMENTS:
            continue
        if blob_offset + 8 > length:
            raise ValueError("invalid entitlements blob offset")
        blob_magic, blob_length = struct.unpack_from(">II", blob, blob_offset)
        if blob_magic != CSMAGIC_ENTITLEMENTS or blob_length < 8 \
                or blob_offset + blob_length > length:
            raise ValueError("invalid entitlements blob")
        entitlements = plistlib.loads(blob[blob_offset + 8:blob_offset + blob_length])
        if not isinstance(entitlements, dict):
            raise ValueError("entitlements blob is not a dictionary")
        return entitlements
    return None


def inspect_slice(data):
    endian, wide = MACH_HEADERS[bytes(data[:4])]
    count, command_bytes = struct.unpack_from(endian + "II", data, 16)
    offset = 32 if wide else 28
    end = offset + command_bytes
    if end > len(data) or count > command_bytes // 8:
        raise ValueError("invalid Mach-O command table")
    symbols = 0
    coverage = 0
    entitlements = None
    seen_code_signature = False
    for _ in range(count):
        command, length = struct.unpack_from(endian + "II", data, offset)
        if length < 8 or offset + length > end:
            raise ValueError("invalid Mach-O command")
        if command == 2:
            if length < 24:
                raise ValueError("invalid symbol table command")
            symbols, = struct.unpack_from(endian + "I", data, offset + 12)
        if command == LC_CODE_SIGNATURE:
            if length < 16 or seen_code_signature:
                raise ValueError("invalid code signature command")
            seen_code_signature = True
            data_offset, data_size = struct.unpack_from(endian + "II", data, offset + 8)
            entitlements = parse_entitlements(data, data_offset, data_size)
        if command == (0x19 if wide else 0x1):
            section_offset, stride = (72, 80) if wide else (56, 68)
            if length < section_offset:
                raise ValueError("invalid segment command")
            sections, = struct.unpack_from(endian + "I", data, offset + section_offset - 8)
            if sections > (length - section_offset) // stride:
                raise ValueError("invalid section table")
            for index in range(sections):
                pos = offset + section_offset + stride * index
                name = bytes(data[pos:pos + 16])
                if name.startswith((b"__llvm_cov", b"__llvm_prf")):
                    size, = struct.unpack_from(endian + ("Q" if wide else "I"), data, pos + (40 if wide else 36))
                    coverage += size
        offset += length
    return symbols, coverage, entitlements


def seed_failures(relative, entitlements):
    """Check one slice's seeded entitlements against SEED_EXPECTATIONS."""
    expected = SEED_EXPECTATIONS[relative]
    if entitlements is None:
        return [f"{relative}: missing seeded entitlements "
                "(no entitlements blob in code signature)"]
    failures = []
    if expected.get("app_group"):
        groups = entitlements.get("com.apple.security.application-groups")
        if not isinstance(groups, list) or WIDGETS_APP_GROUP not in groups:
            failures.append(f"{relative}: seeded entitlements missing App Group {WIDGETS_APP_GROUP}")
    if expected.get("increased_memory"):
        if entitlements.get("com.apple.developer.kernel.increased-memory-limit") is not True:
            failures.append(f"{relative}: seeded entitlements missing increased-memory-limit")
    if expected.get("dns_settings"):
        providers = entitlements.get("com.apple.developer.networking.networkextension")
        if not isinstance(providers, list) or "dns-settings" not in providers:
            failures.append(f"{relative}: seeded entitlements missing dns-settings")
    if expected.get("networkextension"):
        providers = entitlements.get("com.apple.developer.networking.networkextension")
        if not isinstance(providers, list) or "packet-tunnel-provider" not in providers:
            failures.append(f"{relative}: seeded entitlements missing packet-tunnel-provider")
    keychain = expected.get("keychain")
    if keychain:
        groups = entitlements.get("keychain-access-groups")
        if not isinstance(groups, list) or not all(isinstance(group, str) for group in groups):
            failures.append(f"{relative}: seeded entitlements missing keychain-access-groups")
        else:
            prefixes = set()
            suffixes = []
            for group in groups:
                prefix, dot, suffix = group.partition(".")
                prefixes.add(prefix)
                suffixes.append(suffix if dot else "")
            wanted = (["com.mjorb.seal"] + BOX_KEYCHAIN_SUFFIXES) if keychain == "seal" \
                else ["com.mjorb.seal.BoxLiveProcess"] + BOX_KEYCHAIN_SUFFIXES[1:]
            if suffixes != wanted:
                failures.append(
                    f"{relative}: seeded keychain-access-groups must be "
                    f"{'Seal group + 128 Box groups' if keychain == 'seal' else 'exactly the 128 Box groups'}"
                    f" in order; found {len(groups)} groups")
            if len(prefixes) != 1 or not next(iter(prefixes), "") \
                    or "$(AppIdentifierPrefix)" in " ".join(groups):
                failures.append(
                    f"{relative}: seeded keychain groups must share one expanded "
                    "placeholder team prefix")
    return failures


def audit(ipa):
    missing = REQUIRED.copy()
    failures = []
    seen_required = set()
    with zipfile.ZipFile(ipa) as archive:
        print(f"IPA: {ipa.stat().st_size:,} bytes, expanded: {sum(f.file_size for f in archive.infolist()):,} bytes")
        for entry in archive.infolist():
            if entry.is_dir() or not entry.filename.startswith(APP_PREFIX):
                continue
            relative = entry.filename.removeprefix(APP_PREFIX)
            if any(part.endswith((".dSYM", ".xctest")) for part in relative.split("/")):
                failures.append(f"{relative}: debug or test bundle")
                continue
            # Exactly one TweakLoader, at Frameworks/: a second copy (the app
            # root copy shipped in 1.1.6) would be signed alongside the real
            # one and make any future version skew undebuggable.
            if relative.rsplit("/", 1)[-1] == "TweakLoader.dylib" \
                    and relative != "Frameworks/TweakLoader.dylib":
                failures.append(f"{relative}: duplicate TweakLoader.dylib outside Frameworks/")
                continue
            if relative in REQUIRED:
                if relative in seen_required:
                    failures.append(f"{relative}: duplicate required Mach-O entry")
                    continue
                seen_required.add(relative)
            with archive.open(entry) as handle:
                magic = handle.read(4)
                if magic not in MACH_HEADERS and magic not in FAT_HEADERS:
                    # A required executable that is not Mach-O stays in
                    # ``missing`` and fails below; it must not pass silently.
                    continue
                data = magic + handle.read()
            try:
                results = [inspect_slice(part) for part in slices(data)]
            except (KeyError, ValueError, struct.error, plistlib.InvalidFileException) as error:
                failures.append(f"{relative}: invalid Mach-O ({error})")
                continue
            missing.discard(relative)
            symbols = sum(result[0] for result in results)
            coverage = sum(result[1] for result in results)
            paths = len(set(SOURCE_PATH.findall(data)))
            print(f"{relative}: {entry.compress_size:,} compressed bytes, {symbols:,} symbols, "
                  f"{coverage:,} coverage bytes, {paths:,} absolute source paths")
            if coverage:
                failures.append(f"{relative}: contains release coverage instrumentation")
            if relative in SEED_EXPECTATIONS:
                for result in results:
                    failures.extend(seed_failures(relative, result[2]))
    failures.extend(f"{name}: missing required Mach-O" for name in sorted(missing))
    for failure in failures:
        print(failure, file=sys.stderr)
    return bool(failures)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <Seal.ipa>")
    sys.exit(audit(Path(sys.argv[1])))
