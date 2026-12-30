"""Offline controls for the selector report. No command in the YAML is executed."""
import io
import re
import unittest
from contextlib import redirect_stdout

import yaml

from selector_report import ROOT, STRINGS, navigation, read_flow, report, stats, steps, timer


class SelectorReportTest(unittest.TestCase):
    def test_intro_is_optional_and_upgrade_does_not_clear_state(self):
        fresh = read_flow('smoke.yaml')
        upgrade = read_flow('upgrade.yaml')
        self.assertEqual(steps(fresh, 'launchApp'), [{'clearState': True}])
        self.assertEqual(steps(upgrade, 'launchApp'), [{'stopApp': True}])
        for flow, key in ((fresh, 'local'), (upgrade, 'upgraded')):
            calls = steps(flow, 'runFlow')
            self.assertIn({'file': 'read_total_tracks.yaml', 'env': {'STATS_KEY': key}}, calls)
            self.assertIn('local_timer.yaml', calls)

        probes = {p.checkpoint: p for p in navigation(fresh, upgrade)}
        condition = probes['fresh / intro condition']
        self.assertTrue(condition.matches())
        self.assertFalse(condition._replace(nodes=(STRINGS['home'],)).matches())
        self.assertTrue(probes['fresh / intro action'].matches())
        self.assertTrue(probes['post-upgrade / Home'].matches())

    def test_previous_seed_is_separate_on_both_platforms(self):
        # Static provenance only. Check actual invocations, not file-existence
        # tests or comments mentioning these paths. A retry must use old flows too.
        release = yaml.safe_load((ROOT / '.github/workflows/release.yml').read_text())
        for platform in ('android', 'ios'):
            with self.subTest(platform=platform):
                job = release['jobs'][f'{platform}-upgrade-test']
                scripts = [step.get('run') or step.get('with', {}).get('script', '')
                           for step in job['steps']]
                lines = '\n'.join(scripts).replace('\\\n', ' ').splitlines()
                code = '\n'.join(line for line in lines if not line.lstrip().startswith('#'))
                self.assertIn('git archive "${{ steps.prev.outputs.sha }}" .maestro', code)
                calls = re.findall(r'maestro test [^\n]*? (\S+\.yaml)\s', code)
                self.assertGreaterEqual(len(calls), 2)
                self.assertEqual(set(calls[:-1]), {'/tmp/old-maestro/.maestro/smoke.yaml'})
                self.assertEqual(calls[-1], '.maestro/upgrade.yaml')

    def test_a_matching_upgrade_home_cannot_confirm_an_old_seed(self):
        checks = navigation(read_flow('smoke.yaml'), read_flow('upgrade.yaml'))
        output = io.StringIO()
        with redirect_stdout(output):
            misses = report([p for p in checks if p.checkpoint == 'post-upgrade / Home'])
        self.assertEqual(misses, 0)
        self.assertIn('Previous-tag seed: UNCHECKED', output.getvalue())
        self.assertIn('preservation is unverified', output.getvalue())

    def test_independent_probes_expose_later_failures(self):
        fresh, upgrade = read_flow('smoke.yaml'), read_flow('upgrade.yaml')
        # A synthetic first failure must not hide the other observations.
        before = list(navigation(fresh, upgrade))
        steps(fresh, 'extendedWaitUntil')[0]['visible'] = 'missing fixture node'
        after = list(navigation(fresh, upgrade))
        self.assertTrue(before[0].matches())
        self.assertFalse(after[0].matches())
        self.assertEqual(before[1:], after[1:])

    def test_stats_empty_and_populated_are_different_observations(self):
        commands = read_flow('read_total_tracks.yaml')
        probes = {p.checkpoint: p for p in stats(commands)}
        empty = probes['stats / no history']
        populated = probes['stats / populated history']
        self.assertNotIn(STRINGS['totalTracksCompleted'], empty.nodes[0])
        self.assertIn(STRINGS['totalTracksCompleted'], populated.nodes[0])
        self.assertEqual(probes['stats / copy count'].nodes, populated.nodes)
        # Contrast the leading integer consumed by the old parseInt call.
        self.assertRegex('12\nTotal Tracks Completed', r'^\s*\d+')
        self.assertNotRegex(populated.nodes[0], r'^\s*\d+')

    def test_elapsed_control_rejects_zero_and_another_duration(self):
        probes = {p.checkpoint: p for p in timer(read_flow('local_timer.yaml'))}
        clock = probes['timer / elapsed']
        self.assertTrue(clock.matches())
        for value in ('00:00 of 03:00', '00:02 of 10:00', 'Pause'):
            self.assertFalse(clock._replace(nodes=(value,)).matches(), value)
        for action in ('pause', 'paused', 'resume', 'resumed', 'Close', 'Home'):
            self.assertTrue(probes['timer / ' + action].matches(), action)


if __name__ == '__main__':
    unittest.main()
