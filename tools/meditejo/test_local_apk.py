"""Offline legacy script checks. Requires /bin/zsh.

Run with python3 -I tools/meditejo/test_local_apk.py
"""
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ('build_apk.sh', 'build_android.sh', 'build_all.sh')
APK = 'build/app/outputs/apk/prod/release/app-prod-release.apk'
# Source the public pin from the supported route without running that script.
PIN = re.search(r'(?m)^expected=([a-f0-9]{64})$',
                (ROOT / 'tools/meditejo/build_apk.sh').read_text())[1]

# Only these stubs and a few basic file/text utilities are on PATH.
STUB = r'''#!/bin/sh
tool=${0##*/}
echo "$tool $*" >> "$LOG"
case "$tool" in
    git) echo 'version: previous' ;;
    flutter)
        [ "$1" = build ] || exit 0
        case "$CASE" in
            failed) echo "Build failed" >&2; exit 1 ;;
            missing) exit 0 ;;
            unsigned_name) echo unsigned > "${APK%.apk}-unsigned.apk" ;;
            empty) : > "$APK" ;;
            unsigned) echo unsigned > "$APK" ;;
            *) echo signed > "$APK" ;;
        esac ;;
    apksigner)
        [ "$1 $2" = "verify --print-certs" ] || exit 1
        read -r content < "$3" || exit 1
        [ "$content" = signed ] || exit 1
        [ "$CASE" != wrong ] || PIN=wrong
        echo "Signer #1 certificate DN: fake"
        echo "Signer #1 certificate SHA-256 digest: $PIN"
        if [ "$CASE" = multiple ]; then echo "Signer #2 certificate DN: fake"; fi
        if [ "$CASE" = invalid ]; then exit 1; fi ;;
    adb)
        if [ "$CASE" = changed ]; then echo unsigned > "$APK"; fi
        printf 'List of devices attached\nstub\tdevice\n' ;;
    fastlane)
        if [ "$CASE" = changed_after_upload ]; then
            for file in ../dated_apks/*.apk; do echo unsigned > "$file"; done
        fi ;;
    bundle)
        if [ "$1" = install ]; then
            for file in ../dated_apks/*.apk; do echo unsigned > "$file"; done
        fi ;;
esac
'''


class LocalApkTest(unittest.TestCase):
    def invoke(self, script, case):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'legacy checkout'
            bin_dir = root / 'bin'
            bin_dir.mkdir(parents=True)
            for name in ('awk', 'basename', 'cp', 'cut', 'date', 'dirname', 'grep',
                         'head', 'mkdir', 'sed', 'tr'):
                (bin_dir / name).symlink_to(shutil.which(name))
            for name in ('git', 'flutter', 'apksigner', 'adb', 'mcp', 'fastlane', 'open', 'bundle'):
                if name == 'apksigner' and case == 'no_verifier':
                    continue
                if name == 'bundle' and case != 'changed':
                    continue
                (bin_dir / name).write_text(STUB)
                (bin_dir / name).chmod(0o755)
            for name in (*SCRIPTS, 'tools/meditejo/local_apk.sh'):
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / name, root / name)
            (root / 'pubspec.yaml').write_text('version: 1.0.0+1\n')
            (root / 'android').mkdir()
            if case != 'no_config':
                (root / 'android/keystore.properties').write_text('# fixture only\n')
            (root / 'android/Gemfile').touch()
            (Path(tmp) / 'play-store-credentials.json').touch()
            apk = root / APK
            apk.parent.mkdir(parents=True)
            if case == 'stale':
                apk.write_text('signed\n')
            if case in ('stale', 'missing'):
                apk.with_name('meditejo-1.0.0.apk').write_text('signed\n')

            log = root / 'calls'
            log.touch()
            args = [f'./{script}']
            if script == 'build_all.sh':
                args.append('--android-only')
            result = subprocess.run(
                args, cwd=root, input='y\n1\n', capture_output=True, text=True, timeout=10,
                env=dict(HOME=tmp, PATH=str(bin_dir), LOG=str(log), CASE=case, PIN=PIN, APK=APK),
            )
            return result, log.read_text()

    def test_no_handoff_on_failure(self):
        for script in SCRIPTS:
            for case, message in (
                ('no_config', 'tools/meditejo/build_apk.sh'),
                ('no_verifier', 'apksigner'),
                ('stale', 'Stale APK'),
                ('failed', 'Build failed'),
                ('missing', 'Missing or invalid'),
                ('unsigned_name', 'Missing or invalid'),
                ('empty', 'Missing or invalid'),
                ('unsigned', 'unsigned or invalid'),
                ('invalid', 'unsigned or invalid'),
                ('wrong', 'pinned'),
                ('multiple', 'pinned'),
            ):
                with self.subTest(script=script, case=case):
                    result, calls = self.invoke(script, case)
                    self.assertNotEqual(result.returncode, 0, calls)
                    self.assertIn(message, result.stderr)
                    self.assertNotRegex(calls, r'(?m)^(adb|mcp|open|fastlane|bundle) ')
                    if case in ('no_config', 'no_verifier'):
                        self.assertNotIn('flutter ', calls)

    def test_recheck_after_build(self):
        for script in ('build_android.sh', 'build_all.sh'):
            with self.subTest(script=script):
                result, calls = self.invoke(script, 'changed')
                self.assertNotEqual(result.returncode, 0, calls)
                self.assertIn('unsigned or invalid', result.stderr)
                self.assertNotRegex(calls, r'install-app|upload_apk')

    def test_android_only_rechecks_after_the_uploader_returns(self):
        result, calls = self.invoke('build_all.sh', 'changed_after_upload')
        self.assertIn('fastlane android upload_apk', calls)
        self.assertNotEqual(result.returncode, 0, calls)
        self.assertIn('unsigned or invalid', result.stderr)
        self.assertNotRegex(calls, r'(?m)^open ')

    def test_only_verified_paths_are_handed_off(self):
        for script in SCRIPTS:
            with self.subTest(script=script):
                result, calls = self.invoke(script, 'signed')
                self.assertEqual(result.returncode, 0, result.stderr + calls)
                self.assertIn('flutter build apk --flavor prod --release', calls)
                self.assertIn(f'apksigner verify --print-certs {APK}', calls)
                if script == 'build_all.sh':
                    dest = re.search(r'fastlane android upload_apk apk_path:(.+\.apk) track:', calls)[1]
                elif script == 'build_android.sh':
                    dest = re.search(r'install-app .* --apk-path (.+\.apk) --grant', calls)[1]
                else:
                    dest = re.search(r'open -R (.+\.apk)', calls)[1]
                self.assertIn(f'apksigner verify --print-certs {dest}\n', calls)


if __name__ == '__main__':
    unittest.main()
