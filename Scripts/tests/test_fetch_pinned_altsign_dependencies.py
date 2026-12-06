import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location('fetch_pinned', Path(__file__).resolve().parents[1] / 'fetch-pinned-altsign-dependencies.py')
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def command(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL).strip()


class TestPrepare(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.parent = self.root / 'dependencies'
        self.parent.mkdir()
        self.pins = []
        for name in ('ldid', 'minizip-ng'):
            remote = self.root / ('remote-' + name)
            command('git', 'init', '-q', str(remote))
            (remote / 'source').write_text('pinned')
            command('git', '-C', str(remote), 'add', '.')
            command('git', '-C', str(remote), '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')
            sha = command('git', '-C', str(remote), 'rev-parse', 'HEAD')
            self.pins.append((name, remote.as_uri(), sha, name == 'ldid'))
            (self.parent / name).mkdir()
            (self.parent / name / 'original').write_text('preserve until fetched')

    def test_expanded_snapshot_replaced_by_exact_pin(self):
        MOD.prepare(self.parent, self.pins)
        for name, _, sha, _ in self.pins:
            p = self.parent / name
            self.assertEqual(command('git', '-C', str(p), 'rev-parse', 'HEAD'), sha)
            self.assertEqual((p / 'source').read_text(), 'pinned')
            self.assertFalse((p / 'original').exists())

    def test_failed_second_fetch_leaves_both_originals(self):
        bad = [self.pins[0], (self.pins[1][0], (self.root / 'missing').as_uri(), self.pins[1][2], False)]
        with self.assertRaises(subprocess.CalledProcessError):
            MOD.prepare(self.parent, bad)
        for name, *_ in self.pins:
            self.assertTrue((self.parent / name / 'original').is_file())

    def test_empty_checkout(self):
        import shutil
        for name, *_ in self.pins:
            shutil.rmtree(self.parent / name)
        MOD.prepare(self.parent, self.pins)
        for name, *_ in self.pins:
            self.assertTrue((self.parent / name / 'source').is_file())

    def test_symlink_destination_refused(self):
        import shutil
        target = self.parent / self.pins[0][0]
        shutil.rmtree(target)
        target.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(ValueError):
            MOD.prepare(self.parent, self.pins)


if __name__ == '__main__':
    unittest.main()
