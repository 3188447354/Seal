#!/usr/bin/env python3
import pathlib
import shutil
import tempfile
import unittest
import runtime_lab as lab


class RuntimeSourceTests(unittest.TestCase):
    def test_archive_files_match(self):
        self.assertEqual(lab.verify_files(lab.SNAPSHOT, lab.load_manifest()), [])

    def test_complete_archive_is_accepted(self):
        self.assertEqual(lab.missing_runtime_files(lab.SNAPSHOT), [])
        self.assertEqual(lab.check(lab.SNAPSHOT, lab.load_manifest()), 0)

    def test_missing_submodule_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory) / 'source'
            shutil.copytree(lab.SNAPSHOT, source)
            (source / 'litehook/src/litehook.h').unlink()
            self.assertIn('litehook/src/litehook.h', lab.missing_runtime_files(source))
            self.assertEqual(lab.check(source, lab.load_manifest()), 2)

    def test_changed_dependency_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory) / 'source'
            shutil.copytree(lab.SNAPSHOT, source)
            with (source / 'fishhook/fishhook.c').open('ab') as stream:
                stream.write(b'\n/* corruption test */\n')
            self.assertEqual(lab.check(source, lab.load_manifest()), 1)

    def test_unexpected_source_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory) / 'source'
            shutil.copytree(lab.SNAPSHOT, source)
            (source / 'litehook/src/unexpected.c').write_text('/* unexpected */')
            self.assertEqual(lab.check(source, lab.load_manifest()), 1)

    def test_changed_source_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory) / 'source'
            shutil.copytree(lab.SNAPSHOT, source)
            target = source / 'LiveContainer/LCBootstrap.m'
            with target.open('ab') as stream:
                stream.write(b'\n/* corruption test */\n')
            self.assertEqual(lab.check(source, lab.load_manifest()), 1)

    def test_hydrate_does_not_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ValueError):
                lab.hydrate(pathlib.Path(directory), lab.load_manifest())


if __name__ == '__main__':
    unittest.main()
