#!/usr/bin/env python3
"""Prepare the exact existing CI dependency pins without cloning over snapshots.

The repository may contain expanded submodule sources (e.g. imported from a
source archive). Fetch both pinned replacements before modifying the workspace.
This entry point is CI-only; it must never replace a developer's local edits.
"""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PINS = (
    ('ldid', 'https://github.com/SideStore/ldid.git', '48b878ae8c1257af7b22f874d7707a2d00f21d53', True),
    ('minizip-ng', 'https://github.com/zlib-ng/minizip-ng.git', '7d2917b47f6a3eae9d2f6d38d94b759158ed931c', False),
)


def git(*args):
    subprocess.run(['git', *map(str, args)], check=True)


def prepare(parent, pins=PINS):
    parent = Path(parent)
    if not parent.is_dir() or parent.is_symlink():
        raise ValueError('Expected real dependency directory')
    for name, _, _, _ in pins:
        if Path(name).name != name or name in ('', '.', '..') or (parent / name).is_symlink():
            raise ValueError('Invalid dependency destination')
    with tempfile.TemporaryDirectory(prefix='.seal-ci-dependencies-', dir=parent) as work:
        work = Path(work)
        for name, url, revision, recursive in pins:
            staged = work / name
            git('clone', '--no-checkout', '--depth', '1', url, staged)
            git('-C', staged, 'fetch', '--depth', '1', 'origin', revision)
            git('-C', staged, 'checkout', '--detach', revision)
            actual = subprocess.check_output(['git', '-C', str(staged), 'rev-parse', 'HEAD'], text=True).strip()
            if actual != revision:
                raise RuntimeError(f'{name}: fetched revision does not match pin')
            if recursive:
                git('-C', staged, 'submodule', 'update', '--init', '--recursive')
        # All remote fetches have succeeded. Keep the old directories until the
        # swaps complete; restore them if a filesystem operation fails.
        installed = []
        backups = []
        try:
            for name, _, _, _ in pins:
                target = parent / name
                backup = work / (name + '-original')
                if target.exists():
                    target.rename(backup)
                    backups.append((backup, target))
                (work / name).rename(target)
                installed.append((target, work / name))
        except OSError:
            for target, staged in reversed(installed):
                target.rename(staged)
            for backup, target in reversed(backups):
                backup.rename(target)
            raise


if __name__ == '__main__':
    if os.environ.get('GITHUB_ACTIONS') != 'true':
        raise SystemExit('This replacement script is for a disposable GitHub Actions checkout only.')
    prepare(ROOT / 'upstream' / 'AltSign' / 'Dependencies')
