"""Fail-closed installer preflight, including macOS Bash 3.2 regressions."""
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts/install-update.sh'


class InstallerPreflight(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = pathlib.Path(self.temp.name)
        self.app = root / 'Mirror.app'
        self.stage = root / '.iPhoneMirror-update-test'
        self.incoming = self.stage / 'extracted/iPhoneMirror Unified.app'
        self.app.mkdir()
        (self.app / 'keep').write_text('original')
        self.incoming.mkdir(parents=True)
        (self.incoming / 'keep').write_text('candidate')

    def invoke(self, *args, expected):
        result = subprocess.run(['/bin/bash', '-x', str(SCRIPT), *map(str, args)],
                                capture_output=True, text=True, timeout=5,
                                start_new_session=True)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertIn(expected, result.stderr)
        self.assertNotIn('+ kill -0 ', result.stderr, result.stderr)
        self.assertEqual((self.app / 'keep').read_text(), 'original')
        self.assertFalse((self.stage / 'previous.app' / 'keep').exists())

    def test_no_arguments(self):
        self.invoke(expected='Invalid installer arguments.')

    def test_wrong_stage_with_live_pid(self):
        self.invoke(os.getpid(), self.app, self.incoming, self.temp.name,
                    expected='Invalid update paths.')

    def test_wrong_incoming_with_live_pid(self):
        self.invoke(os.getpid(), self.app, self.stage / 'wrong.app', self.stage,
                    expected='Invalid update paths.')

    def test_missing_incoming_with_live_pid(self):
        self.incoming.rename(self.stage / 'moved.app')
        self.invoke(os.getpid(), self.app, self.incoming, self.stage,
                    expected='Missing or unsafe update bundle')

    def test_existing_backup_with_live_pid(self):
        (self.stage / 'previous.app').mkdir()
        self.invoke(os.getpid(), self.app, self.incoming, self.stage,
                    expected='Missing or unsafe update bundle')

    def test_symlink_incoming_with_live_pid(self):
        target = self.stage / 'moved.app'
        self.incoming.rename(target)
        self.incoming.symlink_to(target, target_is_directory=True)
        self.invoke(os.getpid(), self.app, self.incoming, self.stage,
                    expected='Missing or unsafe update bundle')


def pid_case(value):
    def test(self):
        self.invoke(value, self.app, self.incoming, self.stage,
                    expected='Invalid app PID.')
        self.assertEqual((self.incoming / 'keep').read_text(), 'candidate')
    return test


for name, value in {
    'zero': '0', 'one': '1', 'negative': '-1', 'empty': '',
    'letters': 'abc', 'leading_zero': '01', 'octal_like': '09',
    'too_large': '2147483648', 'huge': '999999999999999999999',
    'whitespace': ' 123', 'expression': '1+1',
}.items():
    setattr(InstallerPreflight, 'test_pid_' + name, pid_case(value))
