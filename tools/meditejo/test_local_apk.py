"""Offline checks for retired Android entry points. Requires /bin/zsh."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class LegacyAndroidTest(unittest.TestCase):
    def invoke(self, *args):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'legacy checkout'
            root.mkdir()
            for name in ('build_apk.sh', 'build_android.sh', 'build_all.sh'):
                shutil.copy(ROOT / name, root / name)
            # A previously signed output or configured checkout must not
            # revive the retired path. All values and tools here are inert.
            for name in ('android/keystore.properties',
                         'build/app/outputs/apk/prod/release/app-prod-release.apk',
                         'dated_apks/old.apk'):
                fixture = root / name
                fixture.parent.mkdir(exist_ok=True, parents=True)
                fixture.write_text('sentinel')
            tools = root / 'bin'
            tools.mkdir()
            for name in ('adb', 'mcp', 'flutter', 'git', 'bundle', 'fastlane',
                         'open', 'apksigner', 'xcodebuild', 'xcrun', 'sh'):
                tool = tools / name
                tool.write_text('#!/bin/sh\necho "$0" >> "$HOME/calls"\nexit 1\n')
                tool.chmod(0o755)
            result = subprocess.run(
                ['./' + args[0], *args[1:]], cwd=root, input='', timeout=10,
                env=dict(HOME=tmp, PATH=str(tools)), capture_output=True, text=True,
            )
            self.assertFalse((Path(tmp) / 'calls').exists())
            return result

    def test_android_paths_stop_before_build_or_handoff(self):
        for args in (('build_apk.sh',), ('build_android.sh',), ('build_all.sh',),
                     ('build_all.sh', '--android-only'),
                     ('build_all.sh', '--ios-only', '--android-only'),
                     ('build_all.sh', '--android-only', '--ios-only')):
            with self.subTest(args=args):
                result = self.invoke(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('docs/fork/BUILD.md', result.stderr)
                self.assertIn('tools/meditejo/build_apk.sh', result.stderr)

    def test_help_names_the_remaining_mode_without_running_it(self):
        result = self.invoke('build_all.sh', '--help')
        self.assertEqual(result.returncode, 0)
        self.assertIn('--ios-only', result.stdout)
        self.assertIn('docs/fork/BUILD.md', result.stdout)


if __name__ == '__main__':
    unittest.main()
