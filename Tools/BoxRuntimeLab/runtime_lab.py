#!/usr/bin/env python3
"""Pinned upstream runtime baseline; never modifies the Seal app target."""
import argparse
import hashlib
import json
import pathlib
import platform
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
SNAPSHOT = ROOT / 'upstream' / 'LiveContainer'
MANIFEST = pathlib.Path(__file__).with_name('source-manifest.json')
DEPENDENCY_MANIFEST = pathlib.Path(__file__).with_name('dependency-manifest.json')
REPO = 'https://github.com/LiveContainer/LiveContainer.git'
REQUIRED = (
    'LiveContainer/LCBootstrap.m', 'LiveContainer/LCMachOUtils.m',
    'LiveContainer/Tweaks/Dyld.m', 'LiveProcess/main.m',
    'LiveContainerSwiftUI/codesign/CodeSigner.m',
    'TweakLoader/TweakLoader.m', 'TestJITLess/TestJITLess.m',
    'litehook/src/litehook.h', 'litehook/src/litehook.c',
    'litehook/external/include/dyld_cache_format.h', 'litehook/external/include/fixup-chains.h',
    'fishhook/fishhook.h', 'fishhook/fishhook.c',
)


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def load_manifest():
    manifest = json.loads(MANIFEST.read_text())
    if not re.fullmatch(r'[0-9a-f]{40}', manifest['commit']):
        raise ValueError('Invalid pinned commit')
    return manifest


def verify_files(source, manifest):
    bad = []
    for name, expected in manifest['files'].items():
        path = source / name
        if not path.is_file() or path.is_symlink() or digest(path) != expected:
            bad.append(name)
    return bad


def missing_runtime_files(source):
    return [name for name in REQUIRED if not (source / name).is_file()]


def run(args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True)


def check(source, manifest, require_checkout=False):
    mismatches = verify_files(source, manifest)
    if mismatches:
        print('Snapshot mismatch:', *mismatches, sep='\n  ', file=sys.stderr)
        return 1
    print(f"Verified {len(manifest['files'])} pinned upstream files ({manifest['commit']})")
    missing = missing_runtime_files(source)
    if missing:
        print('Missing runtime dependencies:', *missing, sep='\n  ', file=sys.stderr)
        return 2
    if not require_checkout:
        dependencies = json.loads(DEPENDENCY_MANIFEST.read_text())
        expected_paths = set(manifest['files'])
        for name, record in dependencies.items():
            expected_paths.update(record['files'])
            bad = verify_files(source, record)
            if bad:
                print('Dependency archive mismatch:', *bad, sep='\n  ', file=sys.stderr)
                return 1
            print(f"Verified {name} archive {record['commit']} ({len(record['files'])} files); original gitlink not verified.")
        actual_paths = {path.relative_to(source).as_posix() for path in source.rglob('*')
                        if path.is_file() or path.is_symlink()}
        extras = sorted(actual_paths - expected_paths)
        if extras:
            print('Unexpected archive files:', *extras, sep='\n  ', file=sys.stderr)
            return 1
    if require_checkout:
        revision = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
        if revision != manifest['commit']:
            print('Wrong upstream revision:', revision, file=sys.stderr)
            return 1
        status = subprocess.check_output(['git', '-C', str(source), 'submodule', 'status', '--recursive'], text=True)
        if any(line and line[0] != ' ' for line in status.splitlines()):
            print('Uninitialized or mismatched submodule:', status, file=sys.stderr)
            return 2
        paths = {line.split()[1] for line in status.splitlines() if len(line.split()) >= 2}
        if not {'litehook', 'fishhook'}.issubset(paths):
            print('Missing required gitlinks', file=sys.stderr)
            return 2
        if subprocess.check_output(['git', '-C', str(source), 'status', '--porcelain', '--untracked-files=no', '--ignore-submodules=none'], text=True).strip():
            print('Tracked checkout or submodule is modified', file=sys.stderr)
            return 1
    print('Source readiness only; iOS build and runtime not verified.')
    return 0


def hydrate(dest, manifest):
    if dest.exists():
        raise ValueError(f'Refusing to overwrite {dest}')
    dest.parent.mkdir(parents=True, exist_ok=True)
    run(['git', 'init', str(dest)])
    run(['git', 'remote', 'add', 'origin', REPO], dest)
    run(['git', 'fetch', '--depth=1', 'origin', manifest['commit']], dest)
    run(['git', 'checkout', '--detach', 'FETCH_HEAD'], dest)
    run(['git', 'submodule', 'update', '--init', '--recursive'], dest)
    return check(dest, manifest, require_checkout=True)


def build(source, output, manifest, archive_snapshot=False):
    status = check(source, manifest, require_checkout=not archive_snapshot)
    if status:
        return status
    if platform.system() != 'Darwin' or not shutil.which('xcodebuild'):
        print('macOS/Xcode required; no build executed.', file=sys.stderr)
        return 3
    if archive_snapshot:
        # Work on a disposable copy: Xcode may modify its package/workspace metadata.
        staged = output.with_name(output.name + '-archive-source')
        if staged.exists():
            raise ValueError(f'Refusing to overwrite {staged}; choose a new output directory')
        shutil.copytree(source, staged, ignore=shutil.ignore_patterns('.git', '__pycache__'))
        source = staged
        print('Experimental archive build: gitlinks unverified. Not a release build.')
    project = source / 'LiveContainer.xcodeproj'
    output.mkdir(parents=True, exist_ok=True)
    common = ['xcodebuild', '-project', str(project), '-scheme', 'LiveContainer', '-configuration', 'Debug',
              '-sdk', 'iphoneos', '-arch', 'arm64', '-derivedDataPath', str(output)]
    run(common + ['-resolvePackageDependencies', '-onlyUsePackageVersionsFromResolvedFile'])
    run(common + ['-disableAutomaticPackageResolution', 'CODE_SIGNING_ALLOWED=NO', 'build'])
    app = output / 'Build/Products/Debug-iphoneos/LiveContainer.app'
    components = ['LiveContainer', 'PlugIns/LiveProcess.appex/LiveProcess',
                  'Frameworks/LiveContainerShared.framework/LiveContainerShared', 'Frameworks/TweakLoader.dylib']
    absent = [name for name in components if not (app / name).is_file()]
    if absent:
        print('Missing build products:', absent, file=sys.stderr)
        return 4
    print('Unsigned upstream build:', app)
    print('No Seal integration or device acceptance is implied.')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest='action', required=True)
    p = subs.add_parser('check')
    p.add_argument('--source', type=pathlib.Path, default=SNAPSHOT)
    p.add_argument('--checkout', action='store_true')
    p = subs.add_parser('hydrate')
    p.add_argument('--dest', type=pathlib.Path, default=ROOT/'build/BoxRuntimeLab/upstream')
    p = subs.add_parser('build')
    p.add_argument('--source', type=pathlib.Path, default=ROOT/'build/BoxRuntimeLab/upstream')
    p.add_argument('--output', type=pathlib.Path, default=ROOT/'build/BoxRuntimeLab/DerivedData')
    p.add_argument('--archive-snapshot', action='store_true', help='Allow experimental build from hash-verified supplied archives; original gitlinks unverified')
    args = parser.parse_args()
    try:
        manifest = load_manifest()
        if args.action == 'check':
            return check(args.source.resolve(), manifest, args.checkout)
        if args.action == 'hydrate':
            return hydrate(args.dest.resolve(), manifest)
        return build(args.source.resolve(), args.output.resolve(), manifest, args.archive_snapshot)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f'Runtime lab failed: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
