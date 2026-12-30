"""Offline iOS widget source and entitlement checks.

Run with python3 -I tools/meditejo/test_ios_widget_app_group.py
"""
import plistlib
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'ios'


class WidgetAppGroupTest(unittest.TestCase):
    def test_readers_and_entitlements_match_dart_writer(self):
        writer = (ROOT / 'lib/services/home_widget_service.dart').read_text(encoding='utf-8')
        groups = re.findall(
            r"""(?m)^\s*static\s+const\s+String\s+_appGroupId\s*=\s*['"](group\.[\w.-]+)['"]\s*;""",
            writer,
        )
        self.assertEqual(len(groups), 1, 'Expected one Dart widget app group declaration')
        self.assertRegex(
            writer, r'(?m)^\s*await\s+HomeWidget\.setAppGroupId\(\s*_appGroupId\s*\);'
        )
        group = groups[0]

        for name in ('WidgetShared.swift', 'UpNextWidget.swift'):
            with self.subTest(reader=name):
                source = (IOS / 'MeditoWidget' / name).read_text(encoding='utf-8')
                self.assertEqual(
                    re.findall(
                        r'(?m)^\s*private\s+let\s+appGroupId\s*=\s*"([^"]+)"\s*(?://.*)?$',
                        source,
                    ),
                    [group],
                )
                self.assertRegex(
                    source,
                    r'(?m)^\s*let\s+\w+\s*=\s*UserDefaults\(\s*suiteName:\s*appGroupId\s*\)',
                )

        # Include both copies of the extension entitlements and both build variants.
        for target in (
            'Runner/Runner',
            'MeditoWidget/MeditoWidgetExtension',
            'MeditoWidgetExtension',
        ):
            for variant in ('', 'Release'):
                path = IOS / f'{target}{variant}.entitlements'
                with self.subTest(entitlements=path.name, directory=path.parent.name):
                    plist = plistlib.loads(path.read_bytes())
                    allowed = plist['com.apple.security.application-groups']
                    self.assertIsInstance(allowed, list)
                    self.assertIn(group, allowed)


if __name__ == '__main__':
    unittest.main()
