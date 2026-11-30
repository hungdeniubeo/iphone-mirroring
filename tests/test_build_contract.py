"""Build command contract; no macOS compiler is simulated as a real build."""
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

class NativeBuildContract(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.log = self.root / 'xcrun-args'
        for name, source in {
            'uname': '#!/bin/bash\nprintf "arm64\\n"\n',
            'xcrun': '#!/bin/bash\nprintf "%s\\n" "$@" > "$CAPTURE_ARGS"\n',
        }.items():
            f = self.root / name
            f.write_text(source)
            f.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.root)+os.pathsep+os.environ['PATH'], CAPTURE_ARGS=str(self.log))

    def invoke(self, mode):
        output = self.root / 'App with spaces'
        result = subprocess.run(['/bin/bash', str(ROOT/'scripts/compile-native.sh'), mode, str(output)],
                                env=self.env, capture_output=True, text=True, timeout=5)
        return result, output

    def test_production_compiler_target(self):
        result, output = self.invoke('app')
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.log.read_text().splitlines()
        self.assertEqual(args[:3], ['--sdk','macosx','swiftc'])
        self.assertIn('arm64-apple-macos13.0', args)
        self.assertEqual(args[args.index('-swift-version')+1], '5')
        self.assertIn('-O', args)
        self.assertNotIn('MIRROR_UI_TESTS', args)
        self.assertEqual(args[-2:], ['-o', str(output)])
        self.assertEqual([x for x in args if x.endswith('.swift')], ['Protocol.swift','NativeStream.swift','Controls.swift','ReleaseUpdater.swift','DeviceManager.swift','MirrorApp.swift'])

    def test_ui_compiler_matches_production(self):
        result, _ = self.invoke('app')
        self.assertEqual(result.returncode, 0, result.stderr)
        app = self.log.read_text().splitlines()
        result, _ = self.invoke('ui-test')
        self.assertEqual(result.returncode, 0, result.stderr)
        ui = self.log.read_text().splitlines()
        pos = ui.index('-D')
        self.assertEqual(ui[pos:pos+2], ['-D','MIRROR_UI_TESTS'])
        self.assertEqual(ui[:pos]+ui[pos+2:], app)

    def test_invalid_mode_never_invokes_compiler(self):
        result, _ = self.invoke('unknown')
        self.assertEqual(result.returncode, 2)
        self.assertFalse(self.log.exists())

    def test_unknown_test_mode_fails(self):
        result = subprocess.run(['/bin/bash',str(ROOT/'test.sh'),'--unknown'], capture_output=True, timeout=5)
        self.assertEqual(result.returncode,2)
