#!/usr/bin/env python3
"""Report release IPA size and reject coverage instrumentation in bundled Mach-O files."""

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
REQUIRED = {"Seal", "PlugIns/SealTunnel.appex/SealTunnel", "PlugIns/SealLiveActivity.appex/SealLiveActivity",
            "Frameworks/TweakLoader.dylib"}
APP_PREFIX = "Payload/Seal.app/"
SOURCE_PATH = re.compile(rb"(?:/Users/|/home/|/private/var/folders/)[^\x00\r\n]{1,512}?\.(?:swift|cpp|mm|rs|m|c|h)\x00")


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


def inspect_slice(data):
    endian, wide = MACH_HEADERS[bytes(data[:4])]
    count, command_bytes = struct.unpack_from(endian + "II", data, 16)
    offset = 32 if wide else 28
    end = offset + command_bytes
    if end > len(data) or count > command_bytes // 8:
        raise ValueError("invalid Mach-O command table")
    symbols = 0
    coverage = 0
    for _ in range(count):
        command, length = struct.unpack_from(endian + "II", data, offset)
        if length < 8 or offset + length > end:
            raise ValueError("invalid Mach-O command")
        if command == 2:
            if length < 24:
                raise ValueError("invalid symbol table command")
            symbols, = struct.unpack_from(endian + "I", data, offset + 12)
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
    return symbols, coverage


def audit(ipa):
    missing = REQUIRED.copy()
    failures = []
    with zipfile.ZipFile(ipa) as archive:
        print(f"IPA: {ipa.stat().st_size:,} bytes, expanded: {sum(f.file_size for f in archive.infolist()):,} bytes")
        for entry in archive.infolist():
            if entry.is_dir() or not entry.filename.startswith(APP_PREFIX):
                continue
            relative = entry.filename.removeprefix(APP_PREFIX)
            if any(part.endswith((".dSYM", ".xctest")) for part in relative.split("/")):
                failures.append(f"{relative}: debug or test bundle")
                continue
            with archive.open(entry) as handle:
                magic = handle.read(4)
                if magic not in MACH_HEADERS and magic not in FAT_HEADERS:
                    continue
                data = magic + handle.read()
            try:
                results = [inspect_slice(part) for part in slices(data)]
            except (KeyError, ValueError, struct.error) as error:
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
    failures.extend(f"{name}: missing required Mach-O" for name in sorted(missing))
    for failure in failures:
        print(failure, file=sys.stderr)
    return bool(failures)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <Seal.ipa>")
    sys.exit(audit(Path(sys.argv[1])))
