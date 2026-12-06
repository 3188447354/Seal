#!/usr/bin/env python3
"""Build Box development baselines on macOS; never marks production runtime complete."""
import argparse
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
LAB = ROOT / 'Tools' / 'BoxRuntimeLab'


def record_command(name, argv, cwd, logs, products=()):
    logfile = logs / (name + '.log')
    result = {'stage': name, 'command': [str(a) for a in argv], 'log': logfile.name,
              'status': 'failed', 'exit_code': None, 'products': []}
    with logfile.open('w', encoding='utf-8') as out:
        try:
            proc = subprocess.run([str(a) for a in argv], cwd=cwd, stdout=out,
                                  stderr=subprocess.STDOUT, check=False)
            result['exit_code'] = proc.returncode
        except OSError as error:
            print(error, file=out)
        if result['exit_code'] == 0:
            missing = [str(p) for p in products if not p.is_file() or not p.stat().st_size]
            if missing:
                print('Missing/nonempty product check failed:', *missing, sep='\n', file=out)
                result['missing_products'] = missing
            else:
                result['status'] = 'passed'
                result['products'] = [str(p) for p in products]
    print(f"{name}: {result['status']} ({logfile})", flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--source-mode', choices=['archive', 'checkout'], default='archive')
    args = parser.parse_args()
    output = args.output.resolve()
    # No stale build products can satisfy checks on a second run.
    if output.exists():
        parser.error('choose a fresh output path')
    output.mkdir(parents=True)
    logs = output / 'logs'
    logs.mkdir()
    report = {'schema': 1, 'source_mode': args.source_mode, 'platform': platform.system(),
              'production_runtime_verified': False, 'device_verified': False, 'stages': []}
    stages = report['stages']
    def run(name, argv, cwd=ROOT, products=()):
        result = record_command(name, argv, cwd, logs, products)
        stages.append(result)
        return result['status'] == 'passed'
    def skip(name, reason):
        stages.append({'stage': name, 'status': 'blocked', 'reason': reason})
        print(f'{name}: blocked ({reason})', flush=True)
    def save():
        (output / 'report.json').write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n')
    try:
        run('source_integrity', [sys.executable, LAB / 'runtime_lab.py', 'check'])
        run('source_tests', [sys.executable, LAB / 'test_source.py'])
        run('ci_evidence_tests', [sys.executable, LAB / 'test_ci_build.py'])
        if platform.system() != 'Darwin' or not shutil.which('xcodebuild'):
            for name in ('xcode_version', 'upstream_build', 'probe_project', 'probe_build', 'guest_fixtures'):
                skip(name, 'macOS/Xcode required')
            return 3
        if not run('xcode_version', ['xcodebuild', '-version']):
            for name in ('upstream_build', 'probe_project', 'probe_build', 'guest_fixtures'):
                skip(name, 'xcodebuild -version failed')
            return 3
        runtime_source = ROOT / 'upstream' / 'LiveContainer'
        archive_args = ['--archive-snapshot']
        if args.source_mode == 'checkout':
            runtime_source = output / 'upstream-checkout'
            archive_args = []
            hydrated = run('upstream_checkout', [sys.executable, LAB / 'runtime_lab.py', 'hydrate', '--dest', runtime_source])
        else:
            hydrated = True
        if hydrated:
            derived = output / 'upstream-derived'
            app = derived / 'Build/Products/Debug-iphoneos/LiveContainer.app'
            run('upstream_build', [sys.executable, LAB / 'runtime_lab.py', 'build', '--source', runtime_source,
                                   '--output', derived, *archive_args], products=[app / p for p in (
                'LiveContainer', 'PlugIns/LiveProcess.appex/LiveProcess',
                'Frameworks/LiveContainerShared.framework/LiveContainerShared', 'Frameworks/TweakLoader.dylib')])
        else:
            skip('upstream_build', 'exact checkout failed')
        # Stage the spec and sources together, so XcodeGen resolves relative sources correctly.
        probe = output / 'probe-source'
        shutil.copytree(ROOT / 'Tools/BoxRuntimeProbe', probe)
        project = probe / 'BoxRuntimeProbe.xcodeproj'
        if run('probe_project', ['xcodegen', 'generate', '--spec', 'project.yml'], cwd=probe,
               products=[project / 'project.pbxproj']):
            products = output / 'probe-products'
            app = products / 'Debug-iphoneos' / 'BoxRuntimeProbe.app'
            run('probe_build', ['xcodebuild', '-project', project, '-target', 'BoxRuntimeProbe',
                '-configuration', 'Debug', '-sdk', 'iphoneos', '-arch', 'arm64',
                f'SYMROOT={products}', f'OBJROOT={output / "probe-objects"}',
                'CODE_SIGNING_ALLOWED=NO', 'build'], products=[app / 'BoxRuntimeProbe'])
            # Check embedded extension regardless of the Xcode extension embedding directory.
            if stages[-1]['status'] == 'passed':
                candidates = [p for p in app.rglob('BoxProbeScene.appex/BoxProbeScene') if p.is_file() and p.stat().st_size]
                if len(candidates) != 1:
                    stages[-1]['status'] = 'failed'
                    stages[-1]['reason'] = 'expected exactly one embedded BoxProbeScene executable'
                else:
                    stages[-1]['products'].append(str(candidates[0]))
        else:
            skip('probe_build', 'XcodeGen failed')
        fixtures = output / 'fixtures'
        run('guest_fixtures', ['bash', ROOT / 'Tools/BoxGuestFixtures/build.sh', fixtures], products=[fixtures / p for p in (
            'BoxGuestUIKit.ipa', 'BoxGuestSwiftUI.ipa', 'BoxExternalTweak.dylib')])
        return 0 if all(stage['status'] == 'passed' for stage in stages) else 1
    finally:
        save()


if __name__ == '__main__':
    sys.exit(main())
