"""Contract checks: version-specific notes and metadata-only history edits."""
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('release_notes', ROOT / 'scripts/release_notes.py')
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseNotesTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / 'releases').mkdir()
        (self.root / 'dist').mkdir()
        self.version('1.3.1')
        for tag in (*release.HISTORY, release.HISTORY_MIGRATION):
            (self.root / 'releases' / f'{tag}.md').write_text(f'# iPhoneMirror {tag} — Title\n\nNotes for {tag}\n', encoding='utf-8')
        for asset in ('iPhoneMirror-macos-arm64.zip', 'SHA256SUMS.txt'):
            (self.root / 'dist' / asset).write_bytes(b'fixture')
        self.env = patch.dict(os.environ, {'GITHUB_SHA': 'a' * 40})
        self.env.start(); self.addCleanup(self.env.stop)
        self.calls = []
        self.existing = set(release.HISTORY)
        def gh(args, **kwargs):
            self.calls.append(args)
            return subprocess.CompletedProcess(args, int(args[2] == 'view' and args[3] not in self.existing))
        self.gh = patch.object(release.subprocess, 'run', side_effect=gh)
        self.gh.start(); self.addCleanup(self.gh.stop)

    def version(self, value):
        (self.root / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': value}))

    def test_real_current_notes_exist(self):
        tag = release.current_tag(ROOT)
        title, notes = release.read_notes(tag, ROOT)
        self.assertIn(tag, title)
        self.assertTrue(notes.strip())

    def test_create_current_release_only(self):
        release.publish(self.root)
        self.assertEqual(self.calls[0], ['gh', 'release', 'view', 'v1.3.1'])
        cmd = self.calls[1]
        self.assertEqual(cmd[:4], ['gh', 'release', 'create', 'v1.3.1'])
        self.assertIn('dist/iPhoneMirror-macos-arm64.zip', cmd)
        self.assertIn('dist/SHA256SUMS.txt', cmd)
        self.assertEqual(cmd[cmd.index('--target') + 1], 'a' * 40)
        self.assertEqual(cmd[cmd.index('--title') + 1], 'iPhoneMirror v1.3.1 — Title')
        self.assertEqual(cmd[cmd.index('--notes') + 1], 'Notes for v1.3.1\n')

    def test_unimirror_release_contains_both_migration_assets(self):
        self.version('2.2.0')
        (self.root/'releases/v2.2.0.md').write_text('# Unimirror v2.2.0 — Title\n\nNotes\n')
        with self.assertRaisesRegex(ValueError,'assets'):release.publish(self.root)
        (self.root/'dist/Unimirror-macos-arm64.zip').write_bytes(b'new')
        self.calls.clear();release.publish(self.root)
        self.assertIn('dist/Unimirror-macos-arm64.zip',self.calls[1]);self.assertIn('dist/iPhoneMirror-macos-arm64.zip',self.calls[1])
        self.assertIn('Unimirror v2.2.0 — Title',self.calls[1])

    def test_published_assets_untouched(self):
        self.existing.add('v1.3.1'); release.publish(self.root)
        self.assertEqual(len(self.calls), 1)

    def test_missing_notes_fail_before_gh(self):
        (self.root / 'releases/v1.3.1.md').unlink()
        with self.assertRaises(FileNotFoundError): release.publish(self.root)
        self.assertEqual(self.calls, [])

    def test_wrong_note_title_rejected(self):
        (self.root / 'releases/v1.3.1.md').write_text('# iPhoneMirror v1.3.0 — Wrong\nBody')
        with self.assertRaises(ValueError): release.publish(self.root)
        self.assertEqual(self.calls, [])

    def test_invalid_tag_rejected(self):
        self.version('../1.3.1')
        with self.assertRaises(ValueError): release.publish(self.root)
        self.assertEqual(self.calls, [])

    def test_invalid_commit_sha_rejected(self):
        with patch.dict(os.environ, {'GITHUB_SHA': 'main'}):
            with self.assertRaises(ValueError): release.publish(self.root)
        self.assertEqual(len(self.calls), 1)

    def test_missing_zip_rejected(self):
        (self.root / 'dist/iPhoneMirror-macos-arm64.zip').unlink()
        with self.assertRaises(ValueError): release.publish(self.root)
        self.assertEqual(len(self.calls), 1)

    def test_history_only_edits_title_and_notes(self):
        self.existing.add('v1.3.1'); release.refresh_history(self.root)
        edits = [c for c in self.calls if c[2] == 'edit']
        self.assertEqual([c[3] for c in edits], list(release.HISTORY))
        for c in edits:
            self.assertEqual(c[4::2], ['--title', '--notes'])
            self.assertIn(c[3], c[5]); self.assertIn(c[3], c[7])
        self.assertFalse(any(c[2] in ('create', 'upload', 'delete', 'delete-asset') for c in self.calls))

    def test_history_never_fabricates_missing_release(self):
        self.existing = {'v1.3.1', 'v1.3.0'}
        release.refresh_history(self.root)
        self.assertEqual([c[3] for c in self.calls if c[2] == 'edit'], ['v1.3.0'])

    def test_history_requires_new_release(self):
        with self.assertRaises(RuntimeError): release.refresh_history(self.root)
        self.assertEqual(self.calls, [['gh', 'release', 'view', 'v1.3.1']])

    def test_history_migration_not_repeated_on_next_version(self):
        self.version('1.3.2'); release.refresh_history(self.root)
        self.assertEqual(self.calls, [])
