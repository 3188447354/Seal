import pathlib
import sys
import tempfile
import unittest
from ci_build import record_command


class CommandEvidenceTests(unittest.TestCase):
    def test_nonzero_exit_is_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            result = record_command('failure', [sys.executable, '-c', 'raise SystemExit(9)'], path, path)
            self.assertEqual(result['exit_code'], 9)
            self.assertEqual(result['status'], 'failed')

    def test_success_without_required_product_is_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            result = record_command('missing', [sys.executable, '-c', 'pass'], path, path, [path / 'product'])
            self.assertEqual(result['exit_code'], 0)
            self.assertEqual(result['status'], 'failed')
            self.assertEqual(result['missing_products'], [str(path / 'product')])

    def test_success_with_product(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            result = record_command('complete', [sys.executable, '-c', "open('product','w').write('fixture')"], path, path, [path / 'product'])
            self.assertEqual(result['status'], 'passed')
            self.assertEqual(result['products'], [str(path / 'product')])

    def test_missing_tool_is_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            result = record_command('missing-tool', [path / 'not-a-command'], path, path)
            self.assertIsNone(result['exit_code'])
            self.assertEqual(result['status'], 'failed')


if __name__ == '__main__':
    unittest.main()
